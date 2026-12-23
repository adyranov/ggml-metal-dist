#!/usr/bin/env bash
# acestep.cpp runtime validation and benchmarking: run the LM -> synth pipeline
# and check audio.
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
ACE_LM=$BIN_DIR/ace-lm
ACE_SYNTH=$BIN_DIR/ace-synth

# Monotonic seconds between two benchmark_now() readings (stdout). Fails when
# the clock went backwards (defensive; monotonic never does in practice).
bench_elapsed() {
    local start=$1 end=$2
    awk -v a="$start" -v b="$end" 'BEGIN { if (b < a) exit 1; printf "%.6f", b - a }'
}

# Fetch one GGUF and link it into the shared --models dir under its real name.
link_model() {
    local repo=$1 file=$2 dir=$3
    hf_fetch "$repo" "$file" || return 1
    ln -sf "$HF_FILE" "$dir/$file"
}

# Write the manifest-driven request JSON shared by validation and benchmarking.
write_request() {
    local req=$1 lm=$2 dit=$3 caption=$4 steps=$5 duration=$6
    cat > "$req" <<JSON
{
    "lm_model": "$lm",
    "synth_model": "$dit",
    "caption": "$caption",
    "vocal_language": "en",
    "inference_steps": $steps,
    "guidance_scale": 1.0,
    "shift": 3.0,
    "output_format": "wav16",
    "duration": $duration
}
JSON
}

run_pipeline() {
    local name=$1 models_dir=$2 request_dir=$3 lm=$4 dit=$5 caption=$6 steps=$7 duration=$8
    local req log rc=0 wav

    req="$request_dir/req.json"
    rm -rf "$request_dir"
    mkdir -p "$request_dir"
    write_request "$req" "$lm" "$dit" "$caption" "$steps" "$duration"
    log=$(_mktmp)
    describe_test "LM -> synth pipeline (${name}, steps=${steps})" "valid WAV, duration > 0, non-silent"
    show_file request "$req"
    detail "run | ${name} ace-lm"
    echo_cmd "$ACE_LM" --models "$models_dir" --request "$req"
    "$ACE_LM" --models "$models_dir" --request "$req" >"$log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        cat "$log" >&2
        return 1
    fi
    [ -f "$request_dir/req0.json" ] || { detail "lm | no codes json produced"; return 1; }
    show_file "request (lm out)" "$request_dir/req0.json"
    detail "run | ${name} ace-synth"
    echo_cmd "$ACE_SYNTH" --models "$models_dir" --request "$request_dir/req0.json"
    "$ACE_SYNTH" --models "$models_dir" --request "$request_dir/req0.json" >"$log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        cat "$log" >&2
        return 1
    fi
    wav=$(find "$request_dir" -maxdepth 1 -name '*.wav' | sort | head -n1)
    [ -n "$wav" ] || { detail "synth | no wav produced"; return 1; }
    assert_wav "$wav"
    cp "$wav" "$ARTIFACTS_DIR/${name}.wav"
}

run_acestep() {
    local name repo lm enc dit vae caption steps duration run_root models_dir request_dir
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    [ -x "$ACE_LM" ] || die "ace-lm not found at $ACE_LM"
    [ -x "$ACE_SYNTH" ] || die "ace-synth not found at $ACE_SYNTH"
    mkdir -p "$ARTIFACTS_DIR"

    while IFS=$'\t' read -r name repo lm enc dit vae caption steps duration; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Model: ${name}"
        detail "model | ${repo} (lm=${lm}, dit=${dit})"
        run_root="$(tool_work_dir "$TOOL")/run/${name}"
        models_dir="$run_root/models"
        request_dir="$run_root/request"
        rm -rf "$run_root"
        mkdir -p "$models_dir"
        if ! link_model "$repo" "$lm" "$models_dir" ||
            ! link_model "$repo" "$enc" "$models_dir" ||
            ! link_model "$repo" "$dit" "$models_dir" ||
            ! link_model "$repo" "$vae" "$models_dir"; then
            harness_record fail "${name} (download)"
            continue
        fi
        if run_pipeline "$name" "$models_dir" "$request_dir" "$lm" "$dit" "$caption" "$steps" "$duration"; then
            harness_record pass "${name}"
        else
            harness_record fail "${name} (synth)"
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER")

    harness_summary
}

# Performance capture: time the LM, synth, and total pipeline phases with the
# shared monotonic clock, one observation per run per phase. Downloads, request
# staging, and WAV validation stay outside the timed regions. ace-server is an
# async job/SSE contract whose model retention is not provable from the CLI, so
# warm is reported as an explicit unsupported capability, never as relabeled cold.
bench_acestep() {
    local repo_ref name repo lm enc dit vae caption steps duration
    local i rc=0 wav run_root models_dir request_dir
    local t_lm0 t_lm1 t_syn0 t_syn1 t_tot0 t_tot1
    local lm_elapsed synth_elapsed total_elapsed
    bench_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    [ -x "$ACE_LM" ] || die "ace-lm not found at $ACE_LM"
    [ -x "$ACE_SYNTH" ] || die "ace-synth not found at $ACE_SYNTH"
    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    bench_warn "${TOOL}: no provable persistent/server warm path at $(short_ref "$repo_ref"); warm = unsupported"

    while IFS=$'\t' read -r name repo lm enc dit vae caption steps duration; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Bench: ${name}"
        detail "model | ${repo} (lm=${lm}, dit=${dit})"
        run_root="$(tool_work_dir "$TOOL")/run/${name}"
        models_dir="$run_root/models"
        request_dir="$run_root/request"
        rm -rf "$run_root"
        mkdir -p "$models_dir"
        mkdir -p "$request_dir"
        if ! link_model "$repo" "$lm" "$models_dir" ||
            ! link_model "$repo" "$enc" "$models_dir" ||
            ! link_model "$repo" "$dit" "$models_dir" ||
            ! link_model "$repo" "$vae" "$models_dir"; then
            bench_warn "${name}: model download failed"
            bench_row "$name" "s/lm" "n/a"
            bench_row "$name" "s/synth" "n/a"
            bench_row "$name" "s/total" "n/a"
            continue
        fi
        write_request "$request_dir/req.json" "$lm" "$dit" "$caption" "$steps" "$duration"
        for ((i = 0; i < ${BENCH_WARMUPS:-0}; i++)); do
            rm -f "$request_dir/req0.json"
            run_capture "$ACE_LM" --models "$models_dir" --request "$request_dir/req.json" &&
                run_capture "$ACE_SYNTH" --models "$models_dir" --request "$request_dir/req0.json" || true
        done
        for ((i = 0; i < ${BENCH_RUNS:-1}; i++)); do
            # LM phase: process start + model load + LM generation.
            rm -f "$request_dir/req0.json"
            t_tot0=$(benchmark_now)
            t_lm0=$(benchmark_now)
            rc=0
            run_capture "$ACE_LM" --models "$models_dir" --request "$request_dir/req.json" || rc=$?
            t_lm1=$(benchmark_now)
            if [ "$rc" -ne 0 ]; then
                bench_warn "${name}: ace-lm run ${i} failed"
                bench_row "$name" "s/lm" "n/a"
                continue
            fi
            [ -f "$request_dir/req0.json" ] || {
                bench_warn "${name}: run ${i} produced no codes JSON"
                bench_row "$name" "s/lm" "n/a"
                continue
            }
            if lm_elapsed=$(bench_elapsed "$t_lm0" "$t_lm1"); then
                bench_row "$name" "s/lm" "$lm_elapsed" "s" "cold"
            else
                bench_warn "${name}: run ${i} LM timing invalid"
                bench_row "$name" "s/lm" "n/a"
            fi
            # Synth phase: process start + DiT/VAE load + synthesis.
            rm -f "$request_dir"/*.wav
            t_syn0=$(benchmark_now)
            rc=0
            run_capture "$ACE_SYNTH" --models "$models_dir" --request "$request_dir/req0.json" || rc=$?
            t_syn1=$(benchmark_now)
            t_tot1=$(benchmark_now)
            if [ "$rc" -ne 0 ]; then
                bench_warn "${name}: ace-synth run ${i} failed"
                bench_row "$name" "s/synth" "n/a"
                bench_row "$name" "s/total" "n/a"
                continue
            fi
            wav=$(find "$request_dir" -maxdepth 1 -name '*.wav' | sort | head -n1)
            if [ -z "$wav" ] || ! assert_wav "$wav"; then
                bench_warn "${name}: run ${i} WAV validation failed"
                bench_row "$name" "s/synth" "n/a"
                bench_row "$name" "s/total" "n/a"
                continue
            fi
            if synth_elapsed=$(bench_elapsed "$t_syn0" "$t_syn1") &&
                total_elapsed=$(bench_elapsed "$t_tot0" "$t_tot1"); then
                bench_row "$name" "s/synth" "$synth_elapsed" "s" "cold"
                bench_row "$name" "s/total" "$total_elapsed" "s" "cold"
            else
                bench_warn "${name}: run ${i} synth/total timing invalid"
                bench_row "$name" "s/synth" "n/a"
                bench_row "$name" "s/total" "n/a"
            fi
        done
        # Explicit unsupported warm capability (reason in bench_warn above).
        bench_row "$name" "s/lm warm" "n/a" "s" "warm"
        bench_row "$name" "s/synth warm" "n/a" "s" "warm"
        bench_row "$name" "s/total warm" "n/a" "s" "warm"
    done < <(manifest_models "$TOOL" "$MODEL_TIER")

    bench_emit "$TOOL" "$repo_ref"
}

if [ "$TEST_TYPE" = performance ]; then
    bench_acestep "$@"
elif [ "$TEST_TYPE" = integration ]; then
    run_acestep "$@"
elif [ "$TEST_TYPE" = run ]; then
    run_acestep "$@"
elif [ "$TEST_TYPE" = compile ]; then
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    detail "compile | ${TOOL} compiled successfully"
else
    detail "${TEST_TYPE} | skipped for ${TOOL}"
fi
