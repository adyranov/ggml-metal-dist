#!/usr/bin/env bash
# llama.cpp runtime validation and benchmarking.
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
LLAMA_COMPLETION=$BIN_DIR/llama-completion
LLAMA_BENCH=$BIN_DIR/llama-bench

NGL=${NGL:-999}
FA=${FA:-on}
THREADS=${THREADS:-$(ncpu)}
RUN_JINJA=${RUN_JINJA:-1}

if [ "$MODEL_TIER" = smoke ]; then
    CTX=${CTX:-512}
else
    CTX=${CTX:-4096}
fi

run_cli() {
    local label=$1 gguf=$2 np=$3 prompt=$4 expect=$5 ctx=$6 mode=$7
    shift 7
    local common=(--no-warmup)
    [ "$HARNESS_VERBOSE" != 1 ] && common+=(--log-file /dev/null)
    if [ "$mode" = chat ]; then
        set -- "$LLAMA_COMPLETION" -m "$gguf" -ngl "$NGL" -c "$ctx" -n "$np" \
            -fa "$FA" -t "$THREADS" "${common[@]}" \
            --jinja -cnv -st -p "$prompt" "$@"
    else
        set -- "$LLAMA_COMPLETION" -m "$gguf" -ngl "$NGL" -c "$ctx" -n "$np" \
            -fa "$FA" -t "$THREADS" "${common[@]}" \
            -no-cnv -p "$prompt" "$@"
    fi
    detail "run | ${label} (${mode}, n=${np}, ctx=${ctx})"
    if [ -n "$expect" ]; then
        describe_test "${label} ${mode} completion (n=${np}, ctx=${ctx})" "output contains \"${expect}\""
    else
        describe_test "${label} ${mode} completion (n=${np}, ctx=${ctx})" "non-empty completion, exit 0"
    fi
    if ! run_capture "$@" </dev/null; then
        return 1
    fi
    if [ -n "$expect" ]; then
        keywords_present "$RUN_OUTPUT" "$expect" || return 1
    fi
    return 0
}

stage_model() {
    local label=$1 repo=$2 pat=$3 ctx=$4 np=$5 prompt=$6 expect=$7
    shift 7
    phase "Model: ${label}"
    detail "model | ${repo}"
    if ! resolve_hf_gguf "$repo" "$pat"; then
        harness_record fail "${label} (download)"
        return 0
    fi
    local gguf=$GGUF_PATH
    if [ "$MODEL_TIER" = smoke ]; then
        if run_cli "$label [chat]" "$gguf" "$np" "$prompt" "$expect" "$ctx" chat "$@"; then
            harness_record pass "${label} [chat]"
        else
            harness_record fail "${label} (chat)"
        fi
    elif run_cli "$label [raw]" "$gguf" "$np" "$prompt" "$expect" "$ctx" raw "$@"; then
        harness_record pass "${label} [raw]"
    else
        harness_record fail "${label} (raw)"
    fi
    if [ "$RUN_JINJA" = 1 ] && [ "$MODEL_TIER" = full ]; then
        if run_cli "$label [chat]" "$gguf" "$np" "$prompt" "$expect" "$ctx" chat "$@"; then
            harness_record pass "${label} [chat]"
        else
            harness_record fail "${label} (chat)"
        fi
    fi
}

# Extract the first numeric token ("123.45 ± 0.00" → "123.45"); empty when none.
first_number() {
    printf '%s\n' "$1" | awk '
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9]+(\.[0-9]+)?$/) { print $i; exit }
            }
        }
    '
}

# Column-agnostic llama-bench md parse: find the pp512/tg128 cell and read the
# following t/s cell (upstream column layout changed across refs, e.g. b10331
# adds a "threads" column). A missing or non-numeric t/s cell yields n/a.
parse_llama_bench_md() {
    local label=$1 mode=$2 pp512="" tg128="" field value
    local -a cells=()
    while IFS='|' read -r -a cells; do
        local i
        for ((i = 0; i < ${#cells[@]} - 1; i++)); do
            field=${cells[$i]}
            field=${field#"${field%%[![:space:]]*}"}
            field=${field%"${field##*[![:space:]]}"}
            # shellcheck disable=SC2249
            case "$field" in
                pp512)
                    value=${cells[$((i + 1))]}
                    value=${value#"${value%%[![:space:]]*}"}
                    value=${value%"${value##*[![:space:]]}"}
                    pp512=$(first_number "$value")
                    ;;
                tg128)
                    value=${cells[$((i + 1))]}
                    value=${value#"${value%%[![:space:]]*}"}
                    value=${value%"${value##*[![:space:]]}"}
                    tg128=$(first_number "$value")
                    ;;
            esac
        done
    done <<< "$RUN_OUTPUT"
    bench_row "$label" "pp512 t/s" "${pp512:-n/a}" "t/s" "$mode"
    bench_row "$label" "tg128 t/s" "${tg128:-n/a}" "t/s" "$mode"
}

# Extract per-repetition t/s samples from llama-bench -o json output; emits
# "<metric>\t<value>" lines on stdout and exits 1 when no JSON array parses.
parse_llama_bench_json() {
    local json_file
    json_file=$(_mktmp)
    printf '%s' "$RUN_OUTPUT" >"$json_file"
    python3 - "$json_file" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    out = f.read()
start = -1
while True:
    start = out.find("[", start + 1)
    if start < 0:
        raise SystemExit(1)
    end = out.rfind("]")
    if end < start:
        continue
    try:
        tests = json.loads(out[start : end + 1])
    except json.JSONDecodeError:
        continue
    if isinstance(tests, list):
        break
for t in tests:
    if t.get("n_prompt") == 512 and t.get("n_gen") == 0:
        metric = "pp512 t/s"
    elif t.get("n_prompt") == 0 and t.get("n_gen") == 128:
        metric = "tg128 t/s"
    else:
        continue
    for value in t.get("samples_ts", []):
        print(f"{metric}\t{value}")
PY
}

# Cold: each sample is a fresh llama-bench process (single rep, warmup disabled).
bench_llama_cold() {
    local label=$1 gguf=$2 runs=$3
    local i
    for ((i = 1; i <= runs; i++)); do
        if ! run_capture "$LLAMA_BENCH" -m "$gguf" -ngl "$NGL" -fa "$FA" \
            -p 512 -n 128 -r 1 --no-warmup -o md </dev/null; then
            bench_warn "${label}: llama-bench cold run ${i} failed"
            bench_row "$label" "pp512 t/s" "n/a" "t/s" cold
            bench_row "$label" "tg128 t/s" "n/a" "t/s" cold
            return 0
        fi
        parse_llama_bench_md "$label" cold
    done
}

# Warm: one llama-bench process, model loaded once, `runs` native in-process
# repetitions after the native warmup run; per-rep samples come from JSON.
bench_llama_warm() {
    local label=$1 gguf=$2 runs=$3 warmups=$4
    local -a warmup_args=()
    local parsed rc=0 metric value
    [ "$runs" -gt 0 ] || return 0
    # llama-bench b10331 warms up by default (one run per test); map warmups=0
    # to --no-warmup and any positive count to the native warmup.
    [ "$warmups" -gt 0 ] || warmup_args=(--no-warmup)
    if ! run_capture "$LLAMA_BENCH" -m "$gguf" -ngl "$NGL" -fa "$FA" \
        -p 512 -n 128 -r "$runs" ${warmup_args[@]+"${warmup_args[@]}"} -o json </dev/null; then
        bench_warn "${label}: llama-bench warm run failed"
        bench_row "$label" "pp512 t/s" "n/a" "t/s" warm
        bench_row "$label" "tg128 t/s" "n/a" "t/s" warm
        return 0
    fi
    parsed=$(parse_llama_bench_json) || rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$parsed" ]; then
        bench_warn "${label}: llama-bench warm output unparsable or empty"
        bench_row "$label" "pp512 t/s" "n/a" "t/s" warm
        bench_row "$label" "tg128 t/s" "n/a" "t/s" warm
        return 0
    fi
    while IFS=$'\t' read -r metric value; do
        bench_row "$label" "$metric" "$value" "t/s" warm
    done <<< "$parsed"
}

bench_llama() {
    local repo_ref label repo pat samplers ctx np prompt expect
    local mode=${BENCH_MODE:-cold} runs=${BENCH_RUNS:-1} warmups=${BENCH_WARMUPS:-0}
    bench_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    [ -x "$LLAMA_BENCH" ] || die "llama-bench not found at $LLAMA_BENCH"

    while IFS=$'\t' read -r label repo pat samplers ctx np prompt expect; do
        [ -n "$label" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$label" ] || continue
        phase "Bench: ${label}"
        detail "model | ${repo}"
        if ! resolve_hf_gguf "$repo" "$pat"; then
            bench_warn "${label}: model download failed"
            bench_row "$label" "pp512 t/s" "n/a" "t/s" "$mode"
            bench_row "$label" "tg128 t/s" "n/a" "t/s" "$mode"
            continue
        fi
        if [ "$mode" = warm ]; then
            detail "bench | warm: llama-bench in-process repetitions (runs=${runs}, warmups=${warmups})"
            bench_llama_warm "$label" "$GGUF_PATH" "$runs" "$warmups"
        else
            detail "bench | cold: fresh llama-bench process per sample (runs=${runs})"
            bench_llama_cold "$label" "$GGUF_PATH" "$runs"
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER")

    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    bench_emit "$TOOL" "$repo_ref"
}

run_llama() {
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    [ -x "$LLAMA_COMPLETION" ] || die "llama-completion not found at $LLAMA_COMPLETION"

    while IFS=$'\t' read -r label repo pat samplers ctx np prompt expect; do
        [ -n "$label" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$label" ] || continue
        # shellcheck disable=SC2086
        stage_model "$label" "$repo" "$pat" "$ctx" "$np" "$prompt" "$expect" $samplers
    done < <(manifest_models "$TOOL" "$MODEL_TIER")

    harness_summary
}

if [ "$TEST_TYPE" = performance ]; then
    bench_llama "$@"
elif [ "$TEST_TYPE" = integration ]; then
    run_llama "$@"
elif [ "$TEST_TYPE" = build ]; then
    run_llama "$@"
elif [ "$TEST_TYPE" = unit ]; then
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    detail "unit | ${TOOL} compiled successfully (no unit tests configured)"
else
    detail "${TEST_TYPE} | skipped for ${TOOL}"
    exit 0
fi
