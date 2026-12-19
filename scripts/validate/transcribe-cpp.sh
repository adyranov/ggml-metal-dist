#!/usr/bin/env bash
# transcribe.cpp runtime validation and benchmarking.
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
TRANSCRIBE_CLI=$BIN_DIR/transcribe-cli
THREADS=${THREADS:-$(ncpu)}

# Monotonic seconds between two benchmark_now() readings (stdout). Fails when
# the clock went backwards (defensive; monotonic never does in practice).
bench_elapsed() {
    local start=$1 end=$2
    awk -v a="$start" -v b="$end" 'BEGIN { if (b < a) exit 1; printf "%.6f", b - a }'
}

run_cli() {
    local label=$1 model=$2 backend=$3 expected=$4
    local args=(-m "$model" --backend "$backend" --threads "$THREADS" -q)
    detail "run | ${label} (backend=${backend}, threads=${THREADS})"
    describe_test "transcribe jfk.wav (${label}, ${backend})" "transcript contains: ${expected}"
    run_capture "$TRANSCRIBE_CLI" "${args[@]}" "$SAMPLE" </dev/null || return 1
    # transcribe.cpp reports the effective backend as the bound ggml device
    # name (e.g. "backend: MTL0"); fail on CPU/Vulkan fallback.
    assert_metal_backend "$RUN_OUTPUT" "$label" || return 1
    keywords_present "$RUN_OUTPUT" "$expected"
}

run_transcribe() {
    local name repo file expected backend sha256
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    if [ ! -x "$TRANSCRIBE_CLI" ] && [ -x "$BUILD_DIR/bin/transcribe-cli" ]; then
        TRANSCRIBE_CLI="$BUILD_DIR/bin/transcribe-cli"
    fi
    [ -x "$TRANSCRIBE_CLI" ] || die "transcribe-cli not found at $TRANSCRIBE_CLI"

    if [ -n "${BIN_DIR:-}" ] && [ "${RUN_BUILD:-1}" = 0 ] && [ ! -f "${SRC_DIR:-}/samples/jfk.wav" ]; then
        SRC_DIR=$(ensure_source_tree "$TOOL" "$REF")
        export SRC_DIR
    fi

    SAMPLE=${SAMPLE:-$SRC_DIR/samples/jfk.wav}
    detail "transcribe-cpp | sample ${SAMPLE}"
    [ -f "$SAMPLE" ] || die "sample not found: $SAMPLE (set SAMPLE= or clone source)"

    while IFS=$'\t' read -r name repo file expected backend; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Model: ${name}"
        detail "model | ${repo}/${file}"
        sha256=$(manifest_hf_sha256 "$TOOL" "$MODEL_TIER" "$repo" "$file")
        if ! hf_fetch "$repo" "$file" "$file" "$sha256"; then
            harness_record fail "${name} (download)"
            continue
        fi
        if run_cli "$name" "$HF_FILE" "$backend" "$expected"; then
            harness_record pass "${name}"
        else
            harness_record fail "${name} (transcribe)"
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER")

    harness_summary
}

# Performance capture: monotonic cold end-to-end timing around the one-shot
# CLI, one observation per run. The pinned CLI exposes no persistent/native
# warm path (no server binary; --repeat emits only aggregate timings), so warm
# is reported as an explicit unsupported capability, never as relabeled cold.
bench_transcribe() {
    local repo_ref name repo file _expected backend sha256
    local i t0 t1 elapsed
    bench_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    [ -x "$TRANSCRIBE_CLI" ] || die "transcribe-cli not found at $TRANSCRIBE_CLI"
    bench_warn "${TOOL}: no persistent/native warm path at $(short_ref "$repo_ref"); warm = unsupported"

    if [ -n "${BIN_DIR:-}" ] && [ "${RUN_BUILD:-1}" = 0 ] && [ ! -f "${SRC_DIR:-}/samples/jfk.wav" ]; then
        SRC_DIR=$(ensure_source_tree "$TOOL" "$REF")
        export SRC_DIR
    fi

    SAMPLE=${SAMPLE:-$SRC_DIR/samples/jfk.wav}
    detail "transcribe-cpp | sample ${SAMPLE}"
    [ -f "$SAMPLE" ] || die "sample not found: $SAMPLE (set SAMPLE= or clone source)"

    while IFS=$'\t' read -r name repo file _expected backend; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Bench: ${name}"
        detail "model | ${repo}/${file}"
        sha256=$(manifest_hf_sha256 "$TOOL" "$MODEL_TIER" "$repo" "$file")
        if ! hf_fetch "$repo" "$file" "$file" "$sha256"; then
            bench_warn "${name}: model download failed"
            bench_row "$name" "s/e2e" "n/a"
            continue
        fi
        for ((i = 0; i < ${BENCH_RUNS:-1}; i++)); do
            t0=$(benchmark_now)
            if ! run_capture "$TRANSCRIBE_CLI" -m "$HF_FILE" --backend "$backend" --threads "$THREADS" -q "$SAMPLE" </dev/null; then
                bench_warn "${name}: transcribe-cli run ${i} failed"
                bench_row "$name" "s/e2e" "n/a"
                continue
            fi
            t1=$(benchmark_now)
            if ! assert_metal_backend "$RUN_OUTPUT" "$name"; then
                bench_warn "${name}: run ${i} did not run on the Metal backend"
                bench_row "$name" "s/e2e" "n/a"
                continue
            fi
            if elapsed=$(bench_elapsed "$t0" "$t1"); then
                bench_row "$name" "s/e2e" "$elapsed" "s" "cold"
            else
                bench_warn "${name}: run ${i} timing invalid"
                bench_row "$name" "s/e2e" "n/a"
            fi
        done
        # Explicit unsupported warm capability (reason in bench_warn above).
        bench_row "$name" "s/e2e warm" "n/a" "s" "warm"
    done < <(manifest_models "$TOOL" "$MODEL_TIER")

    bench_emit "$TOOL" "$repo_ref"
}

if [ "$TEST_TYPE" = performance ]; then
    bench_transcribe "$@"
elif [ "$TEST_TYPE" = integration ]; then
    run_transcribe "$@"
elif [ "$TEST_TYPE" = build ]; then
    run_transcribe "$@"
elif [ "$TEST_TYPE" = unit ]; then
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    detail "unit | ${TOOL} compiled successfully (no unit tests configured)"
else
    detail "${TEST_TYPE} | skipped for ${TOOL}"
fi
