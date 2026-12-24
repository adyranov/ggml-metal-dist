#!/usr/bin/env bash
# llama.cpp runtime validation and benchmarking.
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
LLAMA_COMPLETION=$BIN_DIR/llama-completion
LLAMA_BENCH=$BIN_DIR/llama-bench
LLAMA_MTMD=$BIN_DIR/llama-mtmd-cli
LLAMA_TTS=$BIN_DIR/llama-tts
LLAMA_SERVER=$BIN_DIR/llama-server
LLAMA_SERVER_PID=
LLAMA_SERVER_PORT=
# TTS output with an "expect" is transcribed back with this model (LLAMA_TTS_CHECK_* in manifest_cli.py)
TTS_CHECK_REPO="ggml-org/Qwen3-ASR-0.6B-GGUF"
TTS_CHECK_FILE="Qwen3-ASR-0.6B-Q8_0.gguf"
TTS_CHECK_MMPROJ="mmproj-Qwen3-ASR-0.6B-Q8_0.gguf"

NGL=${NGL:-999}
FA=${FA:-on}
THREADS=${THREADS:-$(ncpu)}
RUN_JINJA=${RUN_JINJA:-1}

if [ "$MODEL_TIER" = smoke ]; then
    CTX=${CTX:-512}
else
    CTX=${CTX:-4096}
fi
# manifest "shard" of the model being run, set by the model loops
SHARD=

# Resolve the model into GGUF_PATH. A shard is linked next to the model under the second
# split's name, so every binary (llama-bench has no --ple) loads it as part of the model.
resolve_model() {
    local repo=$1 pat=$2 first base dir
    resolve_hf_gguf "$repo" "$pat" || return 1
    [ -n "$SHARD" ] || return 0
    first=$GGUF_PATH
    base=$(basename "$first" -00001-of-00002.gguf)
    [ "$base" != "$(basename "$first")" ] || { bench_warn "${pat}: a shard needs a *-00001-of-00002.gguf model"; return 1; }
    resolve_hf_gguf "$repo" "$SHARD" || return 1
    dir=$VALIDATE_WORK/shards/$base
    mkdir -p "$dir"
    ln -sf "$first" "$dir/${base}-00001-of-00002.gguf"
    ln -sf "$GGUF_PATH" "$dir/${base}-00002-of-00002.gguf"
    GGUF_PATH=$dir/${base}-00001-of-00002.gguf
}

run_cli() {
    local label=$1 gguf=$2 np=$3 prompt=$4 expect=$5 ctx=$6 mode=$7
    shift 7
    # fixed seed: a sampled completion must not miss the expected keyword by chance
    local common=(--no-warmup --seed 42)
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
    if ! resolve_model "$repo" "$pat"; then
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

# Start llama-server on a free local port and wait for GET /health (large
# offloaded models take minutes to load).
start_llama_server() {
    local log port i
    log=$(_mktmp)
    port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
    echo_cmd "$LLAMA_SERVER" "$@" --host 127.0.0.1 --port "$port"
    "$LLAMA_SERVER" "$@" --host 127.0.0.1 --port "$port" >"$log" 2>&1 &
    LLAMA_SERVER_PID=$!
    LLAMA_SERVER_PORT=$port
    for ((i = 1; i <= 300; i++)); do
        if curl -fsS --max-time 2 "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
            return 0
        fi
        kill -0 "$LLAMA_SERVER_PID" 2>/dev/null || break
        sleep 2
    done
    RUN_OUTPUT=$(cat "$log")
    _verbose_replay_log "$log"
    stop_llama_server
    return 1
}

stop_llama_server() {
    if [ -n "$LLAMA_SERVER_PID" ]; then
        kill "$LLAMA_SERVER_PID" 2>/dev/null || true
        wait "$LLAMA_SERVER_PID" 2>/dev/null || true
        LLAMA_SERVER_PID=
    fi
    LLAMA_SERVER_PORT=
}

# POST a JSON body to the running llama-server; the response lands in RUN_OUTPUT.
llama_server_post() {
    local path=$1 body=$2 rc=0
    RUN_OUTPUT=$(curl -fsS --max-time 900 -X POST "http://127.0.0.1:${LLAMA_SERVER_PORT}${path}" \
        -H 'Content-Type: application/json' -d "$body" 2>&1) || rc=$?
    return "$rc"
}

run_vision() {
    local label=$1 gguf=$2 mmproj=$3 media=$4 ctx=$5 np=$6 prompt=$7 expect=$8 task=${VISION_TASK:-image description}
    shift 8
    local common=(--no-warmup --seed 42)
    [ "$HARNESS_VERBOSE" != 1 ] && common+=(--log-file /dev/null)
    describe_test "${label} ${task} (${media##*/})" "output contains \"${expect}\""
    run_capture "$LLAMA_MTMD" -m "$gguf" --mmproj "$mmproj" --image "$media" -ngl "$NGL" \
        -c "$ctx" -n "$np" -fa "$FA" -t "$THREADS" "${common[@]}" --jinja -p "$prompt" "$@" </dev/null || return 1
    keywords_present "$RUN_OUTPUT" "$expect"
}

run_tts() {
    local label=$1 gguf=$2 mmproj=$3 prompt=$4 expect=$5 wav out asr rc=0
    shift 5
    wav="$(_mktmp).wav"
    _TMPFILES+=("$wav")
    describe_test "${label} speech synthesis" "a WAV of at least 1 s${expect:+ that transcribes to \"${expect}\"}"
    run_capture "$LLAMA_TTS" -m "$gguf" --mmproj "$mmproj" -ngl "$NGL" -t "$THREADS" \
        -p "$prompt" -o "$wav" "$@" </dev/null || return 1
    out=$(python3 "$DIST_ROOT/scripts/mediacheck.py" wav "$wav" --min-duration 1.0 --min-bytes 16000 2>&1) || rc=$?
    detail "tts | ${out//$'\n'/ }"
    [ "$rc" -eq 0 ] || return "$rc"
    [ -n "$expect" ] || return 0
    # noise or silence from a broken kernel passes the duration check but not the transcript
    resolve_hf_gguf "$TTS_CHECK_REPO" "$TTS_CHECK_FILE" || return 1
    asr=$GGUF_PATH
    resolve_hf_gguf "$TTS_CHECK_REPO" "$TTS_CHECK_MMPROJ" || return 1
    run_asr "${label} roundtrip" "$asr" "$GGUF_PATH" "$wav" 4096 "$expect" --temp 0
}

# Transcribe through llama-server's OpenAI-compatible /v1/audio/transcriptions.
run_asr() {
    local label=$1 gguf=$2 mmproj=$3 media=$4 ctx=$5 expect=$6 rc=0
    shift 6
    describe_test "${label} transcription of ${media##*/} through llama-server" "transcript contains \"${expect}\""
    start_llama_server -m "$gguf" --mmproj "$mmproj" -ngl "$NGL" -c "$ctx" -fa "$FA" -t "$THREADS" "$@" || return 1
    RUN_OUTPUT=$(curl -fsS --max-time 900 "http://127.0.0.1:${LLAMA_SERVER_PORT}/v1/audio/transcriptions" \
        -F "file=@${media}" --form-string model=asr 2>&1) || rc=$?
    stop_llama_server
    [ "$rc" -eq 0 ] || { detail "asr | ${RUN_OUTPUT//$'\n'/ }"; return "$rc"; }
    RUN_OUTPUT=$(printf '%s' "$RUN_OUTPUT" | python3 -c 'import json, sys; print(json.load(sys.stdin)["text"])' 2>&1) || rc=$?
    detail "asr | ${RUN_OUTPUT//$'\n'/ }"
    [ "$rc" -eq 0 ] || return "$rc"
    keywords_present "$RUN_OUTPUT" "$expect"
}

# "|"-separated sentences: the first two are paraphrases, the third is unrelated.
run_embed() {
    local label=$1 gguf=$2 ctx=$3 prompt=$4 body out rc=0
    shift 4
    describe_test "${label} embeddings through llama-server" "the paraphrase scores closer than the unrelated sentence"
    start_llama_server -m "$gguf" -ngl "$NGL" -c "$ctx" -t "$THREADS" --embedding "$@" || return 1
    body=$(python3 -c 'import json, sys; print(json.dumps({"input": sys.argv[1].split("|")}))' "$prompt")
    llama_server_post /v1/embeddings "$body" || rc=$?
    stop_llama_server
    [ "$rc" -eq 0 ] || return "$rc"
    out=$(printf '%s' "$RUN_OUTPUT" | python3 -c '
import json, math, sys
d = [e["embedding"] for e in sorted(json.load(sys.stdin)["data"], key=lambda e: e["index"])]
def cos(a, b):
    return sum(x * y for x, y in zip(a, b)) / math.sqrt(sum(x * x for x in a) * sum(y * y for y in b))
near, far = cos(d[0], d[1]), cos(d[0], d[2])
print(f"dim={len(d[0])} near={near:.3f} far={far:.3f}")
sys.exit(0 if all(math.isfinite(v) for e in d for v in e) and near > far else 1)
' 2>&1) || rc=$?
    detail "embed | ${out//$'\n'/ }"
    return "$rc"
}

# "|"-separated: the query, the relevant document, then unrelated ones.
run_rerank() {
    local label=$1 gguf=$2 ctx=$3 prompt=$4 body out rc=0
    shift 4
    describe_test "${label} reranking through llama-server" "the relevant document ranks first"
    start_llama_server -m "$gguf" -ngl "$NGL" -c "$ctx" -t "$THREADS" --reranking "$@" || return 1
    body=$(python3 -c 'import json, sys; q, *d = sys.argv[1].split("|"); print(json.dumps({"query": q, "documents": d}))' "$prompt")
    llama_server_post /v1/rerank "$body" || rc=$?
    stop_llama_server
    [ "$rc" -eq 0 ] || return "$rc"
    out=$(printf '%s' "$RUN_OUTPUT" | python3 -c '
import json, math, sys
r = sorted(json.load(sys.stdin)["results"], key=lambda e: -e["relevance_score"])
print(" ".join("%d:%.3f" % (e["index"], e["relevance_score"]) for e in r))
sys.exit(0 if all(math.isfinite(e["relevance_score"]) for e in r) and r[0]["index"] == 0 else 1)
' 2>&1) || rc=$?
    detail "rerank | ${out//$'\n'/ }"
    return "$rc"
}

# Multi-token prediction: the model's own MTP head drafts, the main model verifies.
run_mtp() {
    local label=$1 gguf=$2 ctx=$3 np=$4 prompt=$5 expect=$6 body out rc=0
    shift 6
    describe_test "${label} chat with MTP drafting through llama-server" \
        "draft tokens accepted${expect:+, output contains \"${expect}\"}"
    start_llama_server -m "$gguf" -ngl "$NGL" -c "$ctx" -fa "$FA" -t "$THREADS" \
        --spec-type draft-mtp --spec-draft-n-max 3 --spec-draft-p-min 0.6 "$@" || return 1
    body=$(python3 -c 'import json, sys; print(json.dumps({"messages": [{"role": "user", "content": sys.argv[1]}], "max_tokens": int(sys.argv[2]), "seed": 42}))' "$prompt" "$np")
    llama_server_post /v1/chat/completions "$body" || rc=$?
    stop_llama_server
    [ "$rc" -eq 0 ] || return "$rc"
    out=$(printf '%s' "$RUN_OUTPUT" | python3 -c '
import json, sys
r = json.load(sys.stdin)
t = r.get("timings", {})
drafted, accepted, tps = t.get("draft_n", 0), t.get("draft_n_accepted", 0), t.get("predicted_per_second", 0)
print(f"draft_n={drafted} accepted={accepted} tg={tps:.1f} t/s")
print(r["choices"][0]["message"].get("content") or "")
sys.exit(0 if accepted > 0 else 1)
' 2>&1) || rc=$?
    detail "mtp | ${out%%$'\n'*}"
    [ "$rc" -eq 0 ] || return "$rc"
    [ -z "$expect" ] || keywords_present "$out" "$expect"
}

stage_mode() {
    local mode=$1 label=$2 repo=$3 pat=$4 mmproj=$5 media=$6 ctx=$7 np=$8 prompt=$9 expect=${10}
    shift 10
    local gguf mmproj_path="" ok=0
    phase "Model: ${label}"
    detail "model | ${repo}"
    if ! resolve_model "$repo" "$pat"; then
        harness_record fail "${label} (download)"
        return 0
    fi
    gguf=$GGUF_PATH
    if [ -n "$mmproj" ]; then
        if ! resolve_hf_gguf "$repo" "$mmproj"; then
            harness_record fail "${label} (mmproj download)"
            return 0
        fi
        mmproj_path=$GGUF_PATH
    fi
    if [ -n "$media" ] && [ ! -f "${SRC_DIR:-}/$media" ]; then
        SRC_DIR=$(ensure_source_tree "$TOOL" "$REF")
    fi
    case "$mode" in
        vision) run_vision "$label" "$gguf" "$mmproj_path" "$SRC_DIR/$media" "$ctx" "$np" "$prompt" "$expect" "$@" && ok=1 ;;
        ocr) VISION_TASK="text reading" run_vision "$label" "$gguf" "$mmproj_path" "$SRC_DIR/$media" "$ctx" "$np" "$prompt" "$expect" "$@" && ok=1 ;;
        tts) run_tts "$label" "$gguf" "$mmproj_path" "$prompt" "$expect" "$@" && ok=1 ;;
        asr) run_asr "$label" "$gguf" "$mmproj_path" "$SRC_DIR/$media" "$ctx" "$expect" "$@" && ok=1 ;;
        embed) run_embed "$label" "$gguf" "$ctx" "$prompt" "$@" && ok=1 ;;
        rerank) run_rerank "$label" "$gguf" "$ctx" "$prompt" "$@" && ok=1 ;;
        mtp) run_mtp "$label" "$gguf" "$ctx" "$np" "$prompt" "$expect" "$@" && ok=1 ;;
        *) die "unknown llama-cpp model mode: ${mode}" ;;
    esac
    if [ "$ok" = 1 ]; then
        harness_record pass "${label} [${mode}]"
    else
        harness_record fail "${label} (${mode})"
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

# Cold: each sample is a fresh llama-bench process (single rep, warmup disabled).
bench_llama_cold() {
    local label=$1 gguf=$2 runs=$3
    shift 3
    local i
    for ((i = 1; i <= runs; i++)); do
        if ! run_capture "$LLAMA_BENCH" -m "$gguf" -ngl "$NGL" -fa "$FA" \
            -p 512 -n 128 -r 1 --no-warmup -o md "$@" </dev/null; then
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
    shift 4
    local -a warmup_args=()
    local parsed rc=0 metric value
    [ "$runs" -gt 0 ] || return 0
    # llama-bench b10331 warms up by default (one run per test); map warmups=0
    # to --no-warmup and any positive count to the native warmup.
    [ "$warmups" -gt 0 ] || warmup_args=(--no-warmup)
    if ! run_capture "$LLAMA_BENCH" -m "$gguf" -ngl "$NGL" -fa "$FA" \
        -p 512 -n 128 -r "$runs" ${warmup_args[@]+"${warmup_args[@]}"} -o json "$@" </dev/null; then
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

# Modes without a llama-bench workload are timed end to end, one validation run per sample
# (cold). The expected-output check is skipped: for TTS it transcribes the audio back.
bench_llama_task() {
    local kind=$1 label=$2 i fails start end
    shift 2
    for ((i = 0; i < ${BENCH_RUNS:-1}; i++)); do
        fails=$FAIL
        start=$(benchmark_now)
        stage_mode "$kind" "$label" "$@"
        end=$(benchmark_now)
        if [ "$FAIL" = "$fails" ]; then
            bench_row "$label" "s/run" "$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.3f", e - s }')" s cold
        else
            bench_row "$label" "s/run" "n/a" s cold
        fi
    done
}

# Speculative decoding: greedy generation t/s through llama-server for the manifest prompt,
# without and with MTP drafting; one server per setting, one unrecorded request first to
# compile its kernels.
bench_llama_mtp() {
    local label=$1 gguf=$2 ctx=$3 np=$4 prompt=$5 body metric i tps
    shift 5
    local spec=()
    body=$(python3 -c 'import json, sys; print(json.dumps({"messages": [{"role": "user", "content": sys.argv[1]}], "max_tokens": int(sys.argv[2]), "temperature": 0, "seed": 42}))' "$prompt" "$np")
    for metric in "chat t/s" "chat mtp t/s"; do
        [ "$metric" = "chat t/s" ] || spec=(--spec-type draft-mtp --spec-draft-n-max 3 --spec-draft-p-min 0.6)
        if ! start_llama_server -m "$gguf" -ngl "$NGL" -c "$ctx" -fa "$FA" -t "$THREADS" ${spec[@]+"${spec[@]}"} "$@"; then
            bench_warn "${label}: llama-server failed to start"
            bench_row "$label" "$metric" "n/a" "t/s" warm
            continue
        fi
        for ((i = 0; i <= ${BENCH_RUNS:-1}; i++)); do
            if ! llama_server_post /v1/chat/completions "$body" ||
                ! tps=$(printf '%s' "$RUN_OUTPUT" | python3 -c 'import json, sys; print(json.load(sys.stdin)["timings"]["predicted_per_second"])' 2>/dev/null); then
                bench_warn "${label}: ${metric} request failed"
                tps=n/a
            fi
            [ "$i" -eq 0 ] || bench_row "$label" "$metric" "$tps" "t/s" warm
        done
        stop_llama_server
    done
}

bench_llama() {
    local repo_ref label repo pat samplers ctx np prompt expect args kind mmproj media
    local mode=${BENCH_MODE:-cold} runs=${BENCH_RUNS:-1} warmups=${BENCH_WARMUPS:-0}
    bench_reset
    harness_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    [ -x "$LLAMA_BENCH" ] || die "llama-bench not found at $LLAMA_BENCH"

    while IFS=$'\037' read -r label repo pat samplers ctx np prompt expect args kind mmproj media SHARD; do
        [ -n "$label" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$label" ] || continue
        phase "Bench: ${label}"
        case "$kind" in
            vision | ocr | tts | asr | embed | rerank)
                # shellcheck disable=SC2086
                bench_llama_task "$kind" "$label" "$repo" "$pat" "$mmproj" "$media" "$ctx" "$np" "$prompt" "" $samplers $args
                continue
                ;;
            *) ;;
        esac
        detail "model | ${repo}"
        if ! resolve_model "$repo" "$pat"; then
            bench_warn "${label}: model download failed"
            bench_row "$label" "pp512 t/s" "n/a" "t/s" "$mode"
            bench_row "$label" "tg128 t/s" "n/a" "t/s" "$mode"
            continue
        fi
        if [ "$mode" = warm ]; then
            detail "bench | warm: llama-bench in-process repetitions (runs=${runs}, warmups=${warmups})"
            # shellcheck disable=SC2086
            bench_llama_warm "$label" "$GGUF_PATH" "$runs" "$warmups" $args
        else
            detail "bench | cold: fresh llama-bench process per sample (runs=${runs})"
            # shellcheck disable=SC2086
            bench_llama_cold "$label" "$GGUF_PATH" "$runs" $args
        fi
        if [ "$kind" = mtp ]; then
            # shellcheck disable=SC2086
            bench_llama_mtp "$label" "$GGUF_PATH" "$ctx" "$np" "$prompt" $samplers $args
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER" | tr '\t' '\037')

    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    bench_emit "$TOOL" "$repo_ref"
}

run_llama() {
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    [ -x "$LLAMA_COMPLETION" ] || die "llama-completion not found at $LLAMA_COMPLETION"

    # empty fields must keep their place, and TAB is an IFS whitespace character that read collapses
    while IFS=$'\037' read -r label repo pat samplers ctx np prompt expect args mode mmproj media SHARD; do
        [ -n "$label" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$label" ] || continue
        if [ -n "$mode" ]; then
            # shellcheck disable=SC2086
            stage_mode "$mode" "$label" "$repo" "$pat" "$mmproj" "$media" "$ctx" "$np" "$prompt" "$expect" $samplers $args
        else
            # shellcheck disable=SC2086
            stage_model "$label" "$repo" "$pat" "$ctx" "$np" "$prompt" "$expect" $samplers $args
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER" | tr '\t' '\037')

    harness_summary
}

if [ "$TEST_TYPE" = performance ]; then
    bench_llama "$@"
elif [ "$TEST_TYPE" = integration ]; then
    run_llama "$@"
elif [ "$TEST_TYPE" = run ]; then
    run_llama "$@"
elif [ "$TEST_TYPE" = compile ]; then
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    detail "compile | ${TOOL} compiled successfully"
else
    detail "${TEST_TYPE} | skipped for ${TOOL}"
    exit 0
fi
