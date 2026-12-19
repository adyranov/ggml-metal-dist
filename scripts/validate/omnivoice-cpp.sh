#!/usr/bin/env bash
# omnivoice.cpp runtime validation and benchmarking: synthesize speech and check the WAV output.
set -euo pipefail

TEST_TYPE=build
MODEL_TIER=smoke
TARGET_MODEL=
REF=
RUN_BUILD=1
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=../lib.sh
. "$SCRIPT_DIR/../lib.sh"
parse_validate_cli "$@"

TOOL=$(basename "$0" .sh)
TTS_CLI=$BIN_DIR/omnivoice-tts
TTS_SERVER=$BIN_DIR/tts-server

BENCH_MODE=${BENCH_MODE:-cold}
BENCH_RUNS=${BENCH_RUNS:-3}
BENCH_WARMUPS=${BENCH_WARMUPS:-0}

TTS_SERVER_PID=
TTS_SERVER_PORT=



run_tts() {
    local name=$1 model=$2 codec=$3 lang=$4 text=$5
    local out_wav log rc=0
    out_wav="$ARTIFACTS_DIR/${name}.wav"
    log=$(_mktmp)
    describe_test "TTS synth (${name}, lang=${lang})" "valid WAV, duration > 0, non-silent"
    detail "run | ${name} (lang=${lang})"
    echo_cmd "$TTS_CLI" --model "$model" --codec "$codec" --lang "$lang" -o "$out_wav"
    printf '%s\n' "$text" | "$TTS_CLI" --model "$model" --codec "$codec" --lang "$lang" -o "$out_wav" >"$log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        cat "$log" >&2
        return 1
    fi
    assert_wav "$out_wav"
}

run_omnivoice() {
    local name repo model_file codec_file lang text out_dir
    local model_path codec_path
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    [ -x "$TTS_CLI" ] || die "omnivoice-tts not found at $TTS_CLI"
    mkdir -p "$ARTIFACTS_DIR"

    while IFS=$'\t' read -r name repo model_file codec_file lang text; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Model: ${name}"
        detail "model | ${repo}/${model_file} + ${codec_file}"
        if ! hf_fetch "$repo" "$model_file"; then
            harness_record fail "${name} (download model)"
            continue
        fi
        model_path=$HF_FILE
        if ! hf_fetch "$repo" "$codec_file"; then
            harness_record fail "${name} (download codec)"
            continue
        fi
        codec_path=$HF_FILE
        if run_tts "$name" "$model_path" "$codec_path" "$lang" "$text"; then
            harness_record pass "${name}"
        else
            harness_record fail "${name} (synth)"
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER")

    harness_summary
}

# --- performance ---

# Run one untimed cold synthesis (process start includes model load).
cli_synth() {
    local model=$1 codec=$2 lang=$3 text=$4 out_wav=$5 log rc=0
    log=$(_mktmp)
    printf '%s\n' "$text" | "$TTS_CLI" --model "$model" --codec "$codec" --lang "$lang" -o "$out_wav" >"$log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        cat "$log" >&2
        return 1
    fi
}

# Time one cold synthesis with the shared monotonic clock; prints elapsed seconds.
cli_synth_timed() {
    local model=$1 codec=$2 lang=$3 text=$4 out_wav=$5 log rc=0 start end
    log=$(_mktmp)
    echo_cmd "$TTS_CLI" --model "$model" --codec "$codec" --lang "$lang" -o "$out_wav"
    start=$(benchmark_now)
    printf '%s\n' "$text" | "$TTS_CLI" --model "$model" --codec "$codec" --lang "$lang" -o "$out_wav" >"$log" 2>&1 || rc=$?
    end=$(benchmark_now)
    if [ "$rc" -ne 0 ]; then
        cat "$log" >&2
        return 1
    fi
    awk -v s="$start" -v e="$end" 'BEGIN { printf "%.6f", e - s }'
}

# Validate a WAV via scripts/mediacheck.py (same constraints as assert_wav);
# prints its duration in seconds.
wav_duration() {
    local wav=$1 out rc=0
    out=$(python3 "$DIST_ROOT/scripts/mediacheck.py" wav "$wav" --min-duration 0.1 --min-bytes 16000 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf '%s\n' "$out" >&2
        return 1
    fi
    detail "wav | ${out}"
    printf '%s\n' "$out" | sed -n 's/.*duration=\([0-9][0-9.]*\).*/\1/p'
}

# Real-time factor: synthesis wall seconds per second of output audio.
rtf_of() {
    awk -v e="$1" -v d="$2" 'BEGIN { printf "%.3f", e / d }'
}

bench_cold() {
    local name repo model_file codec_file lang text
    local model_path codec_path out_wav
    local i elapsed duration rtf fail_count

    while IFS=$'\t' read -r name repo model_file codec_file lang text; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Bench: ${name} (cold)"
        detail "model | ${repo}/${model_file} + ${codec_file}"
        if ! hf_fetch "$repo" "$model_file"; then
            bench_warn "${name}: model download failed"
            bench_row "$name" "tts" "n/a" s cold
            bench_row "$name" "duration" "n/a" s cold
            bench_row "$name" "rtf" "n/a" x cold
            continue
        fi
        model_path=$HF_FILE
        if ! hf_fetch "$repo" "$codec_file"; then
            bench_warn "${name}: codec download failed"
            bench_row "$name" "tts" "n/a" s cold
            bench_row "$name" "duration" "n/a" s cold
            bench_row "$name" "rtf" "n/a" x cold
            continue
        fi
        codec_path=$HF_FILE
        fail_count=0
        for ((i = 1; i <= BENCH_WARMUPS; i++)); do
            out_wav="$ARTIFACTS_DIR/${name}-cold-warmup-${i}.wav"
            if ! cli_synth "$model_path" "$codec_path" "$lang" "$text" "$out_wav"; then
                bench_warn "${name}: cold warmup ${i} failed"
            fi
        done
        for ((i = 1; i <= BENCH_RUNS; i++)); do
            out_wav="$ARTIFACTS_DIR/${name}-cold-${i}.wav"
            rm -f "$out_wav"
            detail "run | ${name} cold ${i}/${BENCH_RUNS}"
            if ! elapsed=$(cli_synth_timed "$model_path" "$codec_path" "$lang" "$text" "$out_wav"); then
                bench_warn "${name}: cold run ${i} failed"
                fail_count=$((fail_count + 1))
                continue
            fi
            if ! duration=$(wav_duration "$out_wav"); then
                bench_warn "${name}: cold run ${i} produced an invalid WAV"
                fail_count=$((fail_count + 1))
                continue
            fi
            [ -n "$duration" ] || {
                bench_warn "${name}: cold run ${i} produced no duration"
                fail_count=$((fail_count + 1))
                continue
            }
            rtf=$(rtf_of "$elapsed" "$duration")
            bench_row "$name" "tts" "$elapsed" s cold
            bench_row "$name" "duration" "$duration" s cold
            bench_row "$name" "rtf" "$rtf" x cold
        done
        if [ "$fail_count" -eq "$BENCH_RUNS" ] && [ "$BENCH_RUNS" -gt 0 ]; then
            bench_warn "${name}: all ${BENCH_RUNS} cold runs failed"
            bench_row "$name" "tts" "n/a" s cold
            bench_row "$name" "duration" "n/a" s cold
            bench_row "$name" "rtf" "n/a" x cold
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER")
}

# JSON body for the OpenAI-compatible /v1/audio/speech endpoint.
speech_body() {
    python3 -c 'import json, sys; print("{\"input\":" + json.dumps(sys.argv[1]) + ",\"response_format\":\"wav\"}")' "$1"
}

# Start tts-server with the model+codec loaded and wait for GET /health.
start_server() {
    local model=$1 codec=$2 lang=$3 log port i
    log=$(_mktmp)
    port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
    "$TTS_SERVER" --model "$model" --codec "$codec" --lang "$lang" \
        --host 127.0.0.1 --port "$port" >"$log" 2>&1 &
    TTS_SERVER_PID=$!
    TTS_SERVER_PORT=$port
    for ((i = 1; i <= 30; i++)); do
        if curl -fsS --max-time 2 "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
            detail "warm | tts-server ready on 127.0.0.1:${port} (pid ${TTS_SERVER_PID})"
            return 0
        fi
        if ! kill -0 "$TTS_SERVER_PID" 2>/dev/null; then
            cat "$log" >&2
            TTS_SERVER_PID=
            TTS_SERVER_PORT=
            return 1
        fi
        sleep 2
    done
    bench_warn "tts-server did not answer /health within 60s"
    cat "$log" >&2
    stop_server
    return 1
}

stop_server() {
    if [ -n "$TTS_SERVER_PID" ]; then
        kill "$TTS_SERVER_PID" 2>/dev/null || true
        wait "$TTS_SERVER_PID" 2>/dev/null || true
        TTS_SERVER_PID=
    fi
    TTS_SERVER_PORT=
}

# One untimed warm request through the persistent server.
server_synth() {
    local text=$1 out_wav=$2 rc=0
    curl -fsS --max-time 300 -o "$out_wav" -X POST "http://127.0.0.1:${TTS_SERVER_PORT}/v1/audio/speech" \
        -H 'Content-Type: application/json' \
        -d "$(speech_body "$text")" || rc=$?
    [ "$rc" -eq 0 ]
}

# One timed warm request (server keeps the model loaded); prints elapsed seconds.
server_synth_timed() {
    local text=$1 out_wav=$2 rc=0 body start end
    body=$(speech_body "$text")
    echo_cmd curl -fsS --max-time 300 -o "$out_wav" -X POST "http://127.0.0.1:${TTS_SERVER_PORT}/v1/audio/speech" \
        -H 'Content-Type: application/json' -d "$body"
    start=$(benchmark_now)
    curl -fsS --max-time 300 -o "$out_wav" -X POST "http://127.0.0.1:${TTS_SERVER_PORT}/v1/audio/speech" \
        -H 'Content-Type: application/json' \
        -d "$body" || rc=$?
    end=$(benchmark_now)
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    awk -v s="$start" -v e="$end" 'BEGIN { printf "%.6f", e - s }'
}

bench_warm() {
    local name repo model_file codec_file lang text
    local model_path codec_path out_wav
    local i elapsed duration rtf fail_count

    while IFS=$'\t' read -r name repo model_file codec_file lang text; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Bench: ${name} (warm)"
        detail "model | ${repo}/${model_file} + ${codec_file}"
        if ! hf_fetch "$repo" "$model_file"; then
            bench_warn "${name}: model download failed"
            bench_row "$name" "tts" "n/a" s warm
            bench_row "$name" "duration" "n/a" s warm
            bench_row "$name" "rtf" "n/a" x warm
            continue
        fi
        model_path=$HF_FILE
        if ! hf_fetch "$repo" "$codec_file"; then
            bench_warn "${name}: codec download failed"
            bench_row "$name" "tts" "n/a" s warm
            bench_row "$name" "duration" "n/a" s warm
            bench_row "$name" "rtf" "n/a" x warm
            continue
        fi
        codec_path=$HF_FILE
        if ! start_server "$model_path" "$codec_path" "$lang"; then
            bench_warn "${name}: warm benchmarking unsupported — tts-server did not become ready"
            bench_row "$name" "tts" "n/a" s warm
            bench_row "$name" "duration" "n/a" s warm
            bench_row "$name" "rtf" "n/a" x warm
            continue
        fi
        fail_count=0
        for ((i = 1; i <= BENCH_WARMUPS; i++)); do
            out_wav="$ARTIFACTS_DIR/${name}-warm-warmup-${i}.wav"
            if ! server_synth "$text" "$out_wav"; then
                bench_warn "${name}: warm warmup ${i} failed"
            fi
        done
        for ((i = 1; i <= BENCH_RUNS; i++)); do
            out_wav="$ARTIFACTS_DIR/${name}-warm-${i}.wav"
            rm -f "$out_wav"
            detail "run | ${name} warm ${i}/${BENCH_RUNS}"
            if ! elapsed=$(server_synth_timed "$text" "$out_wav"); then
                bench_warn "${name}: warm run ${i} failed"
                fail_count=$((fail_count + 1))
                continue
            fi
            if ! duration=$(wav_duration "$out_wav"); then
                bench_warn "${name}: warm run ${i} produced an invalid WAV"
                fail_count=$((fail_count + 1))
                continue
            fi
            [ -n "$duration" ] || {
                bench_warn "${name}: warm run ${i} produced no duration"
                fail_count=$((fail_count + 1))
                continue
            }
            rtf=$(rtf_of "$elapsed" "$duration")
            bench_row "$name" "tts" "$elapsed" s warm
            bench_row "$name" "duration" "$duration" s warm
            bench_row "$name" "rtf" "$rtf" x warm
        done
        stop_server
        if [ "$fail_count" -eq "$BENCH_RUNS" ] && [ "$BENCH_RUNS" -gt 0 ]; then
            bench_warn "${name}: all ${BENCH_RUNS} warm runs failed"
            bench_row "$name" "tts" "n/a" s warm
            bench_row "$name" "duration" "n/a" s warm
            bench_row "$name" "rtf" "n/a" x warm
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER")
}

# Explicit unsupported warm capability: no persistent server path at the pinned ref.
bench_warm_unsupported() {
    local name
    bench_warn "${TOOL}: warm benchmarking unsupported — tts-server not found at ${TTS_SERVER}"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        bench_row "$name" "tts" "n/a" s warm
        bench_row "$name" "duration" "n/a" s warm
        bench_row "$name" "rtf" "n/a" x warm
    done < <(manifest_models "$TOOL" "$MODEL_TIER" | cut -f1)
}

bench_omnivoice() {
    local repo_ref
    bench_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    [ -x "$TTS_CLI" ] || die "omnivoice-tts not found at $TTS_CLI"
    mkdir -p "$ARTIFACTS_DIR"
    if [ "$BENCH_MODE" = warm ]; then
        command -v curl >/dev/null 2>&1 || die "curl not found (required for warm tts-server requests)"
        if [ -x "$TTS_SERVER" ]; then
            bench_warm
        else
            bench_warm_unsupported
        fi
    else
        bench_cold
    fi
    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    bench_emit "$TOOL" "$repo_ref" --mode "$BENCH_MODE" --runs "$BENCH_RUNS" --warmups "$BENCH_WARMUPS"
}

if [ "$TEST_TYPE" = performance ]; then
    bench_omnivoice "$@"
elif [ "$TEST_TYPE" = integration ]; then
    run_omnivoice "$@"
elif [ "$TEST_TYPE" = build ]; then
    run_omnivoice "$@"
elif [ "$TEST_TYPE" = unit ]; then
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    detail "unit | ${TOOL} compiled successfully (no unit tests configured)"
else
    detail "${TEST_TYPE} | skipped for ${TOOL}"
fi
