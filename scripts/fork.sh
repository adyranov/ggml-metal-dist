#!/usr/bin/env bash
# Thin harness for a local ggml fork: smoke/full build validation across manifest
# tools, and fast A/B benchmarking of two fork variants.
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

DIST=$DIST_ROOT/scripts/dist.sh
RESULTS_ROOT=$DIST_ROOT/bench-results
CACHE=$RESULTS_ROOT/cache

usage() {
    case "${1:-}" in
        smoke | full)
            cat << EOF
Usage: fork.sh $1 [--fork DIR] [--tools a,b] [--dry-run]

Run 'dist.sh validate <tool> --type run --tier $1' against the fork for every
manifest tool with a run pipeline. Builds stay incremental (no --clean), a
failing tool does not stop the run, and the exit status is nonzero if any failed.

    --fork DIR    ggml fork checkout (default: ../ggml next to this repo)
    --tools a,b   only these tools
    --dry-run     print the plan without building or running
EOF
            ;;
        ab)
            cat << 'EOF'
Usage: fork.sh ab A B [--level ops|llama] [options]

A/B two variants of the fork. A and B are fork refs (branch, tag, SHA) or
WORKTREE (the fork's working tree, uncommitted edits included). Sides run
interleaved in rounds: odd rounds A then B, even rounds B then A.

    --fork DIR       ggml fork checkout (default: ../ggml next to this repo)
    --level L        ops (test-backend-ops, default) or llama (llama-bench)
    --env-a K=V      env var for side A only (repeatable)
    --env-b K=V      env var for side B only (repeatable)
    --rounds R       interleaved rounds (default 4)
    --ops a,b        ops level: ops to run (default MUL_MAT,MUL_MAT_ID,FLASH_ATTN_EXT)
    --filter RE      ops level: test-backend-ops -p filter (default: per-op decode
                    and prefill shapes, see default_filter; 'all' = full perf suite)
    --models a,b     llama level: llama-cpp manifest model names
                    (default Muse-Glimmer-1.5-30B,MiniCPM5-15B-A2.5B)
    --fa auto|on|off llama level: flash attention (default auto)
    --reps K         llama level: llama-bench repetitions per invocation (default 2)
    --dry-run        print the plan without building or running
EOF
            ;;
        report)
            cat << 'EOF'
Usage: fork.sh report --host LABEL [--fork DIR] [--tools a,b] [--runs N] [--readme FILE] [--dry-run]

Benchmark every full-tier model of the model-serving tools (llama-cpp,
stable-diffusion-cpp, crispasr, acestep-cpp) against the fork, one tool at a
time, and write its rows into the table between the benchmark markers of
README.md; the rows of tools not run are kept. llama-cpp runs llama-bench
in-process repetitions (warm, median of 3); the other tools time each workload end
to end, model load included, once after one warm-up run (cold).

    --host LABEL  hardware line printed above the table, e.g. "Intel Mac, discrete AMD GPU (16 GB)"
    --fork DIR    ggml fork checkout (default: ../ggml next to this repo)
    --tools a,b   only these tools (the other tools' rows stay as they are)
    --runs N      samples per model (default 3 for llama-cpp, 1 otherwise)
    --readme FILE file to update (default: README.md of this repo)
    --dry-run     print the plan without building or running
EOF
            ;;
        *)
            cat << 'EOF'
Usage: fork.sh <command> [options]

Commands:
    smoke   build-validate every manifest tool against the fork (smoke tier)
    full    same, full tier
    ab      A/B two fork variants (ops or llama level)
    report  benchmark every full-tier model and update the README table

Each run writes bench-results/<cmd>-<UTC>-<pid>/ (manifest.json, state.json,
results.jsonl, summary.txt, logs/). Try: fork.sh <command> --help
EOF
            ;;
    esac
}

CMD=
FORK=
TOOLS=
DRY_RUN=0
LEVEL=ops
OPS=MUL_MAT,MUL_MAT_ID,FLASH_ATTN_EXT
FILTER=
MODELS=Muse-Glimmer-1.5-30B,MiniCPM5-15B-A2.5B
FA=auto
ROUNDS=4
REPS=
RUNS=
HOST=
README=$DIST_ROOT/README.md
REPORT_TOOLS="llama-cpp stable-diffusion-cpp crispasr acestep-cpp"
ENV_A=
ENV_B=
OPTS=" "
POS=()

optval() { [ $# -ge 2 ] || die "$1 requires a value"; }

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --fork | --tools | --level | --ops | --filter | --models | --fa | --rounds | --reps | --runs | --host | --readme)
                optval "$@"
                printf -v "$(printf '%s' "${1#--}" | tr '[:lower:]' '[:upper:]')" '%s' "$2"
                OPTS+="${1#--} "
                shift
                ;;
            --env-a | --env-b)
                optval "$@"
                if [ "$1" = --env-a ]; then ENV_A+="$2"$'\n'; else ENV_B+="$2"$'\n'; fi
                OPTS+="${1#--} "
                shift
                ;;
            --dry-run) DRY_RUN=1 ;;
            -h | --help)
                usage "$CMD"
                exit 0
                ;;
            -*) die "unknown option: $1 (see: fork.sh $CMD --help)" ;;
            *) POS+=("$1") ;;
        esac
        shift
    done
}

# Reject options that do not apply to the current command.
allow() {
    local o
    for o in $OPTS; do
        case " $* " in
            *" $o "*) ;;
            *) die "option --${o} does not apply to '${CMD}'" ;;
        esac
    done
}

ensure_cmake() {
    command -v cmake > /dev/null 2>&1 && return 0
    [ -x /opt/local/bin/cmake ] || die "cmake not found (install it or put it on PATH)"
    PATH=$PATH:/opt/local/bin
    export PATH
}

resolve_fork() {
    FORK=${FORK:-$DIST_ROOT/../ggml}
    [ -d "$FORK" ] || die "fork directory not found: $FORK"
    FORK=$(cd "$FORK" && pwd -P)
}

# --- run dir ---
RUN_DIR=
LOGS=
RUN_STARTED=

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

start_run() {
    RUN_STARTED=$(now_utc)
    RUN_DIR=$RESULTS_ROOT/${CMD}-$(date -u +%Y%m%dT%H%M%SZ)-$$
    LOGS=$RUN_DIR/logs
    mkdir -p "$LOGS"
    cp "$MANIFEST" "$RUN_DIR/manifest.json"
    MANIFEST=$RUN_DIR/manifest.json
    export MANIFEST
    : > "$RUN_DIR/results.jsonl"
    log "run dir: ${RUN_DIR}"
}

write_state() {
    [ "$DRY_RUN" = 0 ] || return 0
    printf '{"command":"%s","phase":"%s","item":"%s","side":"%s","round":%s,"started":"%s","updated":"%s"}\n' \
        "$CMD" "$1" "${2:-}" "${3:-}" "${4:-null}" "$RUN_STARTED" "$(now_utc)" > "$RUN_DIR/state.json.tmp"
    mv "$RUN_DIR/state.json.tmp" "$RUN_DIR/state.json"
}

# record_samples SIDE REF SHA ENV LEVEL TSV: append one results.jsonl line per
# "key<TAB>metric<TAB>unit<TAB>value" row of TSV.
record_samples() {
    python3 - "$@" "$RUN_DIR/results.jsonl" << 'PY'
import json
import sys

side, ref, sha, env, level, tsv, out = sys.argv[1:]
env_map = dict(kv.split("=", 1) for kv in env.splitlines() if "=" in kv)
with open(tsv, encoding="utf-8") as src, open(out, "a", encoding="utf-8") as dst:
    for line in src:
        parts = line.rstrip("\n").split("\t")
        if len(parts) != 4:
            continue
        key, metric, unit, value = parts
        row = {
            "side": side,
            "ref": ref,
            "sha": sha,
            "env": env_map,
            "level": level,
            "key": key,
            "metric": metric,
            "unit": unit,
            "value": float(value),
        }
        dst.write(json.dumps(row, sort_keys=True) + "\n")
PY
}

# run_logged LOGFILE CMD...: run quietly into LOGFILE; show its tail on failure.
run_logged() {
    local logf=$1 rc=0
    shift
    echo_cmd "$@"
    "$@" > "$logf" 2>&1 < /dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
        tail -n 20 "$logf" >&2
        log "failed (rc=${rc}), full log: ${logf}"
    fi
    return "$rc"
}

fork_head() {
    local sha dirty=
    sha=$(git -C "$FORK" rev-parse HEAD 2> /dev/null) || sha=unknown
    [ -z "$(git -C "$FORK" status --porcelain 2> /dev/null)" ] || dirty=+dirty
    printf '%s%s' "$sha" "$dirty"
}

# --- smoke / full ---

cmd_tier() {
    local tier=$CMD t pipelines start rc secs failed=0 rev ref
    local -a selected=()
    allow fork tools
    resolve_fork
    if [ -n "$TOOLS" ]; then
        for t in ${TOOLS//,/ }; do
            is_manifest_tool "$t" || die "unknown tool: $t (expected one of: $(tools_usage))"
        done
    fi
    while IFS= read -r t; do
        pipelines=$(manifest_tool_field "$t" pipelines)
        case " $pipelines " in
            *" run "*) ;;
            *) continue ;;
        esac
        if [ -n "$TOOLS" ]; then
            case ",${TOOLS}," in
                *",${t},"*) ;;
                *) continue ;;
            esac
        fi
        selected+=("$t")
    done < <(manifest_tools)
    [ ${#selected[@]} -gt 0 ] || die "no tools with a run pipeline selected"
    rev=$(fork_head)

    if [ "$DRY_RUN" = 1 ]; then
        printf 'fork:  %s @ %s\ntier:  %s\n' "$FORK" "$rev" "$tier"
        for t in "${selected[@]}"; do
            printf 'GGML_SOURCE_DIR=%s ./scripts/dist.sh validate %s --type run --tier %s\n' "$FORK" "$t" "$tier"
        done
        return 0
    fi

    start_run
    ensure_cmake
    gpu_lock_acquire
    hf_init_env
    export GGML_SOURCE_DIR=$FORK
    ref=$(git -C "$FORK" rev-parse --abbrev-ref HEAD 2> /dev/null || echo unknown)
    : > "$RUN_DIR/summary.txt"
    printf 'fork %s @ %s, tier %s\n\n%-26s %-6s %8s\n' "$FORK" "$rev" "$tier" tool result seconds >> "$RUN_DIR/summary.txt"
    for t in "${selected[@]}"; do
        write_state validate "$t"
        phase "fork ${tier}: ${t}"
        start=$(date +%s)
        rc=0
        "$DIST" validate "$t" --type run --tier "$tier" 2>&1 | tee "$LOGS/${t}.log" >&2 || rc=$?
        secs=$(($(date +%s) - start))
        if [ "$rc" -eq 0 ]; then
            printf '%-26s %-6s %8s\n' "$t" PASS "$secs" >> "$RUN_DIR/summary.txt"
        else
            failed=$((failed + 1))
            printf '%-26s %-6s %8s\n' "$t" FAIL "$secs" >> "$RUN_DIR/summary.txt"
        fi
        printf '%s\twall\ts\t%s\n' "$t" "$secs" > "$LOGS/${t}.tsv"
        record_samples fork "$ref" "$rev" "" "$tier" "$LOGS/${t}.tsv"
    done
    write_state finished
    printf '\n%s of %s tools failed\n' "$failed" "${#selected[@]}" >> "$RUN_DIR/summary.txt"
    cat "$RUN_DIR/summary.txt"
    [ "$failed" -eq 0 ]
}

# --- ab ---

REFS=()
SHAS=()
DIRS=()
MODEL_NAMES=()
MODEL_PATHS=()

side_name() { [ "$1" = 0 ] && printf A || printf B; }
side_env() { [ "$1" = 0 ] && printf '%s' "$ENV_A" || printf '%s' "$ENV_B"; }
# Interleave: odd rounds run A then B, even rounds B then A.
round_order() { [ $(($1 % 2)) -eq 1 ] && printf '0 1' || printf '1 0'; }

# side_run IDX LOGFILE CMD...: run CMD with the side's env vars applied.
side_run() {
    local idx=$1 logf=$2 kv
    local -a envs=()
    shift 2
    while IFS= read -r kv; do
        [ -z "$kv" ] || envs+=("$kv")
    done <<< "$(side_env "$idx")"
    run_logged "$logf" env ${envs[@]+"${envs[@]}"} "$@"
}

# Sets REFS/SHAS/DIRS[idx]. A SHA gets a fixed cache dir; WORKTREE is re-synced every run.
variant_resolve() {
    local idx=$1 ref=$2 full
    REFS[idx]=$ref
    if [ "$ref" = WORKTREE ]; then
        SHAS[idx]=$(fork_head)
        DIRS[idx]=$CACHE/worktree
    else
        full=$(git -C "$FORK" rev-parse --verify --quiet "${ref}^{commit}") ||
            die "cannot resolve '${ref}' in ${FORK}"
        SHAS[idx]=$full
        DIRS[idx]=$CACHE/${full:0:12}
    fi
}

# Populate DIR/src: git archive once per SHA, rsync every run for WORKTREE.
# Sources carry no .git, which prepare_ggml_source does not need (only
# --expected-ggml-head does, and it is not passed).
variant_source() {
    local idx=$1 dir=${DIRS[$1]} tmp
    if [ "${REFS[$idx]}" = WORKTREE ]; then
        mkdir -p "$dir/src"
        rsync -a --delete --exclude='.git' --exclude='/build/' --exclude='/build-*/' "$FORK/" "$dir/src/"
    elif [ ! -d "$dir/src" ]; then
        tmp=$dir/src.tmp.$$
        rm -rf "$tmp"
        mkdir -p "$tmp"
        git -C "$FORK" archive "${SHAS[$idx]}" | tar -x -C "$tmp"
        mv "$tmp" "$dir/src"
    fi
}

build_ops() {
    local dir=$1 a
    local -a cc=()
    if cmake_ccache_init; then
        while IFS= read -r a; do
            cc+=("$a")
        done < <(cmake_ccache_args)
    fi
    run_logged "$LOGS/build-$(basename "$dir").log" cmake -S "$dir/src" -B "$dir/build" \
        -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_BUILD_TESTS=ON \
        ${cc[@]+"${cc[@]}"} || return 1
    run_logged "$LOGS/build-$(basename "$dir").log" cmake --build "$dir/build" -j "$(ncpu)" --target test-backend-ops
}

build_llama() {
    local dir=$1
    run_logged "$LOGS/build-$(basename "$dir").log" env GGML_SOURCE_DIR="$dir/src" VALIDATE_WORK="$dir/validate" \
        "$DIST" validate llama-cpp --type compile
}

# Record one measured step: TSV rows on stdin become results.jsonl lines.
record_step() {
    local idx=$1 tsv=$2
    cat > "$tsv"
    record_samples "$(side_name "$idx")" "${REFS[$idx]}" "${SHAS[$idx]}" "$(side_env "$idx")" "$LEVEL" "$tsv"
}

# Decode (n=1) and prefill (n=512) shapes of the quant types and head sizes the
# manifest models use. Upstream's full perf suite runs for tens of minutes per side
# and includes shapes past the GPU watchdog on non-Apple GPUs.
default_filter() {
    case "$1" in
        MUL_MAT) printf '%s' 'type_a=(f16|q8_0|q4_0|q4_K|q5_K|q6_K),type_b=f32,m=4096,n=(1|512),k=14336,' ;;
        MUL_MAT_ID) printf '%s' 'type_a=(f16|q8_0|q4_0|q4_K|q6_K),type_b=f32,n_mats=128,n_used=8,b=[^,]*,m=768,n=(1|512),k=2048,' ;;
        FLASH_ATTN_EXT) printf '%s' 'hsk=(64|128|256|576),hsv=[0-9]+,nh=[0-9]+,nr23=\[[0-9,]+\],kv=(4096|8192),nb=(1|512),' ;;
        *) ;;
    esac
}

op_filter() {
    case "$FILTER" in
        all) ;;
        '') default_filter "$1" ;;
        *) printf '%s' "$FILTER" ;;
    esac
}

ops_step() {
    local idx=$1 op=$2 round=$3 side logf bin filter culprit
    local -a args
    side=$(side_name "$idx")
    logf=$LOGS/ops-${op}-r${round}-${side}.log
    bin=${DIRS[$idx]}/build/bin/test-backend-ops
    args=("$bin" perf -b MTL0 -o "$op")
    filter=$(op_filter "$op")
    [ -z "$filter" ] || args+=(-p "$filter")
    write_state run "$op" "$side" "$round"
    side_run "$idx" "$logf" "${args[@]}" || bench_warn "${op} side ${side} round ${round}: test-backend-ops failed"
    # After a command-buffer failure the backend stays broken, so every later case in
    # this process is invalid; name the case that was running.
    if grep -q -e 'kIOAccelCommandBufferCallbackError' -e 'backend is in error state' "$logf"; then
        culprit=$(grep -B1 -m1 -e 'kIOAccelCommandBufferCallbackError' -e 'backend is in error state' "$logf" |
            head -n 1 | sed -e 's/^ *//' -e 's/):.*/)/' | cut -c1-200)
        bench_warn "${op} side ${side} round ${round}: GPU command buffer failed near ${culprit}; later cases in this run are missing"
    fi
    RUN_OUTPUT=$(cat "$logf")
    parse_ggml_perf | awk -F'\t' '{
        print $1 "\tus/run\tus\t" $2
        if ($3 != "") print $1 "\tGFLOPS\tGFLOPS\t" $3
    }' | record_step "$idx" "${logf%.log}.tsv"
}

llama_step() {
    local idx=$1 m=$2 round=$3 side logf
    side=$(side_name "$idx")
    logf=$LOGS/llama-${MODEL_NAMES[$m]}-r${round}-${side}.log
    write_state run "${MODEL_NAMES[$m]}" "$side" "$round"
    if ! side_run "$idx" "$logf" "${DIRS[$idx]}/validate/llama-cpp/build/bin/llama-bench" \
        -m "${MODEL_PATHS[$m]}" -ngl 999 -fa "$FA" -p 512 -n 128 -r "$REPS" -o json; then
        bench_warn "${MODEL_NAMES[$m]} side ${side} round ${round}: llama-bench failed"
        return 0
    fi
    RUN_OUTPUT=$(cat "$logf")
    parse_llama_bench_json | awk -F'\t' -v key="${MODEL_NAMES[$m]}" '{ print key "\t" $1 "\tt/s\t" $2 }' |
        record_step "$idx" "${logf%.log}.tsv"
}

ab_plan() {
    local i op m row
    printf 'fork:    %s\nlevel:   %s\nrounds:  %s (odd: A then B, even: B then A)\n' "$FORK" "$LEVEL" "$ROUNDS"
    for i in 0 1; do
        printf '%s:       %s -> %s\n         src %s/src (%s)\n         env %s\n' "$(side_name "$i")" "${REFS[$i]}" "${SHAS[$i]}" \
            "${DIRS[$i]}" "$([ "${REFS[$i]}" = WORKTREE ] && echo 'rsync every run' || echo 'git archive once')" \
            "$(side_env "$i" | tr '\n' ' ')"
    done
    [ "${DIRS[0]}" != "${DIRS[1]}" ] || printf 'A and B share one source and build; only env differs\n'
    if [ "$LEVEL" = ops ]; then
        printf 'build:   cmake -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON'
        printf ' -DGGML_BUILD_TESTS=ON; --target test-backend-ops\n'
        for op in ${OPS//,/ }; do
            row=$(op_filter "$op")
            printf 'run:     test-backend-ops perf -b MTL0 -o %s' "$op"
            [ -z "$row" ] || printf " -p '%s'" "$row"
            printf '\n'
        done
    else
        printf 'build:   VALIDATE_WORK=<dir>/validate GGML_SOURCE_DIR=<dir>/src dist.sh validate llama-cpp --type compile\n'
        for m in ${MODELS//,/ }; do
            row=$(manifest_models llama-cpp full | awk -F'\t' -v n="$m" '$1 == n { print $2 " " $3; exit }')
            printf 'run:     llama-bench -m %s (%s) -ngl 999 -fa %s -p 512 -n 128 -r %s -o json\n' "$m" "$row" "$FA" "$REPS"
        done
    fi
    printf 'results: %s/ab-<UTC>-<pid>/\n' "$RESULTS_ROOT"
}

cmd_ab() {
    local i m round op idx name repo pat built=" " rc=0 n
    [ ${#POS[@]} -eq 2 ] || die "ab needs two variants: fork.sh ab A B [options]"
    case "$LEVEL" in
        ops) allow fork level ops filter rounds env-a env-b ;;
        llama) allow fork level models fa rounds reps env-a env-b ;;
        *) die "invalid --level: ${LEVEL} (expected ops|llama)" ;;
    esac
    case "$FA" in
        auto | on | off) ;;
        *) die "invalid --fa: ${FA} (expected auto|on|off)" ;;
    esac
    [[ "$ROUNDS" =~ ^[1-9][0-9]*$ ]] || die "invalid --rounds: ${ROUNDS}"
    [ -n "$REPS" ] || REPS=2
    [[ "$REPS" =~ ^[1-9][0-9]*$ ]] || die "invalid --reps: ${REPS}"
    while IFS= read -r i; do
        [ -z "$i" ] || [[ "$i" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || die "invalid env (expected K=V): ${i}"
    done <<< "${ENV_A}${ENV_B}"
    resolve_fork
    for i in 0 1; do
        variant_resolve "$i" "${POS[$i]}"
    done
    if [ "$LEVEL" = llama ]; then
        for m in ${MODELS//,/ }; do
            [ -n "$(manifest_models llama-cpp full | awk -F'\t' -v n="$m" '$1 == n')" ] ||
                die "unknown llama-cpp model: ${m}"
        done
    fi

    if [ "$DRY_RUN" = 1 ]; then
        ab_plan
        return 0
    fi

    start_run
    ensure_cmake
    gpu_lock_acquire
    if [ "$LEVEL" = llama ]; then
        hf_init_env
        for m in ${MODELS//,/ }; do
            IFS=$'\t' read -r name repo pat _ < <(manifest_models llama-cpp full | awk -F'\t' -v n="$m" '$1 == n')
            resolve_hf_gguf "$repo" "$pat" || die "model not available: ${name}"
            MODEL_NAMES+=("$name")
            MODEL_PATHS+=("$GGUF_PATH")
        done
    fi
    for i in 0 1; do
        case "$built" in
            *" ${DIRS[$i]} "*) continue ;;
            *) ;;
        esac
        built+="${DIRS[$i]} "
        write_state build "${REFS[$i]}" "$(side_name "$i")"
        phase "Build ${REFS[$i]} (${LEVEL})"
        variant_source "$i"
        if [ "$LEVEL" = ops ]; then build_ops "${DIRS[$i]}"; else build_llama "${DIRS[$i]}"; fi
    done

    for ((round = 1; round <= ROUNDS; round++)); do
        if [ "$LEVEL" = ops ]; then
            for op in ${OPS//,/ }; do
                for idx in $(round_order "$round"); do
                    ops_step "$idx" "$op" "$round"
                done
            done
        else
            for ((m = 0; m < ${#MODEL_NAMES[@]}; m++)); do
                for idx in $(round_order "$round"); do
                    llama_step "$idx" "$m" "$round"
                done
            done
        fi
    done

    write_state verdict
    {
        printf 'ab %s vs %s (%s level, %s rounds)\n' "${REFS[0]} ${SHAS[0]}" "${REFS[1]} ${SHAS[1]}" "$LEVEL" "$ROUNDS"
        printf 'env A: %s\nenv B: %s\n\n' "$(side_env 0 | tr '\n' ' ')" "$(side_env 1 | tr '\n' ' ')"
    } > "$RUN_DIR/summary.txt"
    python3 "$DIST_ROOT/scripts/benchmark.py" ab "$RUN_DIR/results.jsonl" >> "$RUN_DIR/summary.txt" || rc=$?
    n=$(wc -l < "$RUN_DIR/summary.txt")
    if [ "$n" -gt 50 ]; then
        head -n 45 "$RUN_DIR/summary.txt"
        printf '... %s more rows in %s\n' "$((n - 46))" "$RUN_DIR/summary.txt"
        tail -n 1 "$RUN_DIR/summary.txt"
    else
        cat "$RUN_DIR/summary.txt"
    fi
    return "$rc"
}

# --- report ---

# llama-bench repeats in-process; a cold workload's first run pays file-cache and shader-compile costs, so it is a warm-up
bench_plan() {
    if [ "$1" = llama-cpp ]; then
        mode=warm runs=${RUNS:-3} warmups=0
    else
        mode=cold runs=${RUNS:-1} warmups=1
    fi
}

cmd_report() {
    local t mode runs warmups rc failed=0 rev header
    local -a selected=() artifacts=()
    allow fork tools runs host readme
    [ -n "$HOST" ] || die "report needs --host LABEL (the hardware line printed above the table)"
    [ -z "$RUNS" ] || [[ "$RUNS" =~ ^[1-9][0-9]*$ ]] || die "invalid --runs: ${RUNS}"
    [ -f "$README" ] || die "README not found: ${README}"
    resolve_fork
    for t in $REPORT_TOOLS; do
        [ -z "$TOOLS" ] || case ",${TOOLS}," in *",${t},"*) ;; *) continue ;; esac
        selected+=("$t")
    done
    if [ -n "$TOOLS" ]; then
        for t in ${TOOLS//,/ }; do
            case " $REPORT_TOOLS " in *" $t "*) ;; *) die "report covers: ${REPORT_TOOLS}" ;; esac
        done
    fi
    rev=$(fork_head)

    if [ "$DRY_RUN" = 1 ]; then
        printf 'fork:   %s @ %s\nreadme: %s\n' "$FORK" "$rev" "$README"
        for t in "${selected[@]}"; do
            bench_plan "$t"
            printf 'GGML_SOURCE_DIR=%s ./scripts/dist.sh validate %s --type compile\n' "$FORK" "$t"
            printf './scripts/dist.sh validate %s --type performance --tier full --bin-dir %s' "$t" "$(tool_work_dir "$t")/build/bin"
            printf ' --bench-mode %s --runs %s --warmups %s --bench-output <run>/%s.json\n' "$mode" "$runs" "$warmups" "$t"
        done
        return 0
    fi

    start_run
    ensure_cmake
    export GGML_SOURCE_DIR=$FORK
    for t in "${selected[@]}"; do
        bench_plan "$t"
        write_state bench "$t"
        phase "fork report: ${t}"
        rc=0
        # performance runs never build: compile against the fork, then bench that build
        run_logged "$LOGS/build-${t}.log" "$DIST" validate "$t" --type compile || rc=$?
        if [ "$rc" -eq 0 ]; then
            "$DIST" validate "$t" --type performance --tier full --bin-dir "$(tool_work_dir "$t")/build/bin" \
                --bench-mode "$mode" --runs "$runs" --warmups "$warmups" --bench-output "$RUN_DIR/${t}.json" 2>&1 |
                tee "$LOGS/${t}.log" >&2 || rc=$?
        fi
        if [ "$rc" -eq 0 ] && [ -s "$RUN_DIR/${t}.json" ]; then
            artifacts+=("$RUN_DIR/${t}.json")
        else
            failed=$((failed + 1))
            log "${t}: benchmark failed (rc=${rc}), see ${LOGS}/${t}.log"
        fi
    done
    [ ${#artifacts[@]} -gt 0 ] || die "no tool produced benchmark results"
    write_state readme
    header="${HOST}. Regenerate with \`./scripts/fork.sh report\`; \`--tools a,b\` reruns only those tools."
    python3 "$DIST_ROOT/scripts/benchmark.py" readme --manifest "$MANIFEST" --readme "$README" \
        --header "$header" --fork "$rev" --date "$(date -u +%Y-%m-%d)" "${artifacts[@]}" | tee "$RUN_DIR/summary.txt"
    write_state finished
    [ "$failed" -eq 0 ]
}

CMD=${1:-}
case "$CMD" in
    smoke | full | ab | report)
        shift
        parse_args "$@"
        case "$CMD" in
            ab) cmd_ab ;;
            report) cmd_report ;;
            *) cmd_tier ;;
        esac
        ;;
    -h | --help | help)
        usage
        ;;
    "")
        usage
        exit 1
        ;;
    *) die "unknown command: ${CMD} (expected smoke|full|ab|report)" ;;
esac
