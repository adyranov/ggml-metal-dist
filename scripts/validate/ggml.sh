#!/usr/bin/env bash
# ggml op-level validation and Metal backend benchmarking.
set -euo pipefail

TEST_TYPE=unit
MODEL_TIER=smoke
TARGET_MODEL=
REF=
RUN_BUILD=1
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=../lib.sh
. "$SCRIPT_DIR/../lib.sh"
parse_validate_cli "$@"

TOOL=$(basename "$0" .sh)
TEST_OPS=$BIN_DIR/test-backend-ops

# Correctness (test mode) is the same op-level check as unit smoke for ggml.
# Performance (perf mode) benchmarks the same representative Metal ops on MTL0.

run_ggml() {
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    [ -x "$TEST_OPS" ] || die "test-backend-ops not found at $TEST_OPS"

    if [ "$MODEL_TIER" = smoke ]; then
        phase "Op checks (smoke)"
        for op in MUL_MAT FLASH_ATTN_EXT; do
            describe_test "Metal op ${op} vs CPU reference" "test-backend-ops reports OK"
            check "op:${op}" "$TEST_OPS" test -o "$op" -b MTL0 </dev/null
        done
    else
        phase "Op checks (full suite)"
        describe_test "full Metal op suite vs CPU reference" "test-backend-ops reports OK"
        check "full-suite" "$TEST_OPS" test -b MTL0 </dev/null
    fi

    harness_summary
}

# Parse native perf lines from test-backend-ops perf output:
#   "  MUL_MAT(PARAMS):  8 runs -  123.45 us/run - ..."
# Emits "LABEL<TAB>US" per line (label keeps the op name and params) to stdout.
parse_ggml_perf() {
    printf '%s\n' "$RUN_OUTPUT" | awk '
        /us\/run/ {
            line = $0
            sub(/^[[:space:]]*/, "", line)
            label = substr(line, 1, index(line, "):") + 1)
            for (i = 2; i <= NF; i++) {
                if ($i == "us/run" && $(i - 1) ~ /^[0-9]+(\.[0-9]+)?$/) {
                    print label "\t" $(i - 1)
                    break
                }
            }
        }
    '
}

# Benchmark the representative Metal backend operations used by correctness
# (MUL_MAT + FLASH_ATTN_EXT for smoke, the full perf suite for full). Warm mode
# parses test-backend-ops' native steady-state us/run; cold mode times each op
# process with monotonic wall time. Missing timing output / an unavailable MTL0
# device is reported clearly (warning + n/a row) instead of passing silently.
bench_ggml() {
    local repo_ref mode runs warmups ops=() op i label us args=() start end elapsed n_rows
    bench_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    [ -x "$TEST_OPS" ] || die "test-backend-ops not found at $TEST_OPS"

    mode=${BENCH_MODE:-cold}
    runs=${BENCH_RUNS:-1}
    warmups=${BENCH_WARMUPS:-0}
    if [ "$MODEL_TIER" = smoke ]; then
        ops=(MUL_MAT FLASH_ATTN_EXT)
    else
        ops=(ALL)
    fi

    for op in "${ops[@]}"; do
        phase "Bench: ${op}"
        for ((i = 0; i < warmups; i++)); do
            args=("$TEST_OPS" perf)
            [ "$op" = ALL ] || args+=(-o "$op")
            args+=(-b MTL0)
            run_capture "${args[@]}" </dev/null || true
        done
        for ((i = 0; i < runs; i++)); do
            args=("$TEST_OPS" perf)
            [ "$op" = ALL ] || args+=(-o "$op")
            args+=(-b MTL0)
            if [ "$mode" = warm ]; then
                if ! run_capture "${args[@]}" </dev/null; then
                    bench_warn "${op}: test-backend-ops perf failed"
                    bench_row "$op" "us/run" "n/a" us warm
                    continue
                fi
                n_rows=0
                while IFS=$'\t' read -r label us; do
                    [ -n "$label" ] || continue
                    bench_row "$label" "us/run" "$us" us warm
                    n_rows=$((n_rows + 1))
                done < <(parse_ggml_perf)
                if [ "$n_rows" -eq 0 ]; then
                    bench_warn "${op}: no perf timing output — Metal device 'MTL0' unavailable or op unsupported"
                    bench_row "$op" "us/run" "n/a" us warm
                fi
            else
                start=$(benchmark_now)
                if ! run_capture "${args[@]}" </dev/null; then
                    bench_warn "${op}: test-backend-ops perf failed"
                    bench_row "$op" "wall" "n/a" s cold
                    continue
                fi
                # Cold wall timing is only meaningful when the device was exercised.
                if [ -z "$(parse_ggml_perf)" ]; then
                    bench_warn "${op}: no perf timing output — Metal device 'MTL0' unavailable or op unsupported"
                    bench_row "$op" "wall" "n/a" s cold
                    continue
                fi
                end=$(benchmark_now)
                elapsed=$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.6f", e - s }')
                bench_row "$op" "wall" "$elapsed" s cold
            fi
        done
    done

    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    bench_emit "$TOOL" "$repo_ref"
}

case "$TEST_TYPE" in
    unit|build)
        run_ggml "$@"
        ;;
    performance)
        bench_ggml "$@"
        ;;
    *)
        detail "${TEST_TYPE} | skipped for ${TOOL} (unit/build/performance only)"
        exit 0
        ;;
esac
