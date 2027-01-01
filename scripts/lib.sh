#!/usr/bin/env bash
# Shared helpers for ggml-metal-dist scripts.
set -euo pipefail

DIST_ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
MANIFEST=${MANIFEST:-$DIST_ROOT/manifest.json}
# Minimum macOS for every binary; matches `depends_on macos:` in the Homebrew tap formulae.
MACOS_MIN=26.0

die() { printf 'FATAL: %s\n' "$*" >&2; exit 1; }
# Diagnostics go to stderr so functions can return values via stdout cleanly.
log() { printf '==> %s\n' "$*" >&2; }
need() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

# --- temp file cleanup ---
_TMPFILES=()
_cleanup_tmp() {
    if [ "${_TMPFILES+set}" = set ] && [ "${#_TMPFILES[@]}" -gt 0 ]; then
        rm -f "${_TMPFILES[@]}" 2>/dev/null || true
    fi
}
_on_exit() {
    _cleanup_tmp
    gpu_lock_release
}
trap _on_exit EXIT
_mktmp() { local f; f=$(mktemp); _TMPFILES+=("$f"); printf '%s' "$f"; }

# --- GPU lock ---
# One GPU workload at a time: a mkdir lock whose pid file names the holder. The
# holder exports DIST_GPU_LOCK_HELD=1 so child processes skip acquiring, and
# _on_exit releases it. shortcut: a holder that dies between mkdir and writing
# its pid file leaves a lock that must be removed by hand.
GPU_LOCK_DIR=${GPU_LOCK_DIR:-$DIST_ROOT/.gpu.lock}
_GPU_LOCK_OWNED=0

gpu_lock_acquire() {
    local pid waited=0
    [ "${DIST_GPU_LOCK_HELD:-0}" = 1 ] && return 0
    until mkdir "$GPU_LOCK_DIR" 2> /dev/null; do
        pid=$(cat "$GPU_LOCK_DIR/pid" 2> /dev/null || true)
        if [ -n "$pid" ] && ! kill -0 "$pid" 2> /dev/null; then
            log "gpu lock | stale lock from pid ${pid}, taking over"
            rm -rf "$GPU_LOCK_DIR"
            continue
        fi
        if [ $((waited % 30)) -eq 0 ]; then
            log "gpu lock | waiting for pid ${pid:-unknown} (${waited}s)"
        fi
        sleep 1
        waited=$((waited + 1))
    done
    printf '%s\n' "$$" > "$GPU_LOCK_DIR/pid"
    _GPU_LOCK_OWNED=1
    export DIST_GPU_LOCK_HELD=1
}

gpu_lock_release() {
    [ "$_GPU_LOCK_OWNED" = 1 ] || return 0
    rm -rf "$GPU_LOCK_DIR"
    _GPU_LOCK_OWNED=0
    unset DIST_GPU_LOCK_HELD
}

# --- harness presentation (stderr only) ---
# Colors and emojis when stderr is a TTY. Disable with NO_COLOR or NO_EMOJI.

HARNESS_VERBOSE=${HARNESS_VERBOSE:-0}
HARNESS_TTY=0
USE_COLOR=0
USE_VISUAL=0

if [ -t 2 ] || [ "${HARNESS_FORCE_TTY:-0}" = 1 ]; then
    HARNESS_TTY=1
    [ -z "${NO_COLOR:-}" ] && USE_COLOR=1
    [ -z "${NO_EMOJI:-}" ] && USE_VISUAL=1
fi

if [ "$USE_COLOR" = 1 ]; then
    C_RESET=$'\033[0m'
    C_DIM=$'\033[2m'
    C_BOLD=$'\033[1m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_CYAN=$'\033[36m'
else
    C_RESET= C_DIM= C_BOLD= C_RED= C_GREEN= C_YELLOW= C_BLUE= C_CYAN=
fi

_HARNESS_NL=0

_harness_sep() {
    [ "$HARNESS_VERBOSE" = 1 ] || return 0
    if [ "$_HARNESS_NL" = 1 ]; then
        printf '\n' >&2
    else
        _HARNESS_NL=1
    fi
}

_phase_icon() {
    local title=$1
    [ "$USE_VISUAL" != 1 ] && return 0
    case "$title" in
        📋*|🎉*) return 0 ;;
        Validate\ all*) printf '🚀 ' ;;
        Host*) printf '🖥️  ' ;;
        Validate*) printf '🔬 ' ;;
        Source*|Clone*|Update*) printf '📥 ' ;;
        Build*) printf '🔨 ' ;;
        Prebuilt*) printf '📦 ' ;;
        Op*) printf '⚙️  ' ;;
        Model*) printf '🧪 ' ;;
        Bench*) printf '📊 ' ;;
        All\ tools\ passed*) printf '✅ ' ;;
        *) printf '▸ ' ;;
    esac
}

phase() {
    local title=$1 icon
    icon=$(_phase_icon "$title")
    _harness_sep
    if [ "$USE_COLOR" = 1 ]; then
        printf '%s%s%s%s%s\n' "$C_BLUE" "$icon" "$C_BOLD" "$title" "$C_RESET" >&2
    else
        printf '==> %s%s\n' "$icon" "$title" >&2
    fi
}

detail() {
    [ "$HARNESS_VERBOSE" = 1 ] || return 0
    if [ "$USE_VISUAL" = 1 ]; then
        printf '%s💬 %s%s\n' "$C_DIM" "$*" "$C_RESET" >&2
    else
        printf '%s%s%s\n' "$C_DIM" "$*" "$C_RESET" >&2
    fi
}

# Subsection header inside a phase (--verbose only).
verbose_section() {
    [ "$HARNESS_VERBOSE" = 1 ] || return 0
    if [ "$USE_VISUAL" = 1 ]; then
        _harness_sep
        printf '%s── %s ──%s\n' "$C_DIM" "$1" "$C_RESET" >&2
    else
        _harness_sep
        printf '[%s]\n' "$1" >&2
    fi
}

# Pass stdin to stderr unchanged (full terminal width).
verbose_lines() {
    cat >&2
}

_verbose_cmd_label() {
    local arg cmd=''
    for arg in "$@"; do
        cmd+="$(printf '%q' "$arg") "
    done
    printf '%s' "${cmd% }"
}

# Always print the exact command (stderr). Opt out with NO_CMD_ECHO=1.
echo_cmd() {
    [ "${NO_CMD_ECHO:-0}" = 1 ] && return 0
    local cmd
    cmd=$(_verbose_cmd_label "$@")
    if [ "$USE_VISUAL" = 1 ]; then
        printf '%s$ %s%s\n' "$C_DIM" "$cmd" "$C_RESET" >&2
    else
        printf '$ %s\n' "$cmd" >&2
    fi
}

verbose_cmd_open() {
    echo_cmd "$@"
}

verbose_cmd_close() {
    :
}

_verbose_replay_log() {
    cat "$1" >&2
}

# Stream a command's combined stdout/stderr (--verbose only). VERBOSE is unset so
# cmake/make do not inherit harness verbose mode.
verbose_cmd() {
    local rc=0
    echo_cmd "$@"
    env -u VERBOSE "$@" >&2
    rc=$?
    return "$rc"
}

# Run a sub-command quietly unless --verbose; on failure, replay captured output.
run_q() {
    echo_cmd "$@"
    if [ "$HARNESS_VERBOSE" = 1 ]; then
        env -u VERBOSE "$@" >&2
        return "$?"
    fi
    local log rc=0
    log=$(_mktmp)
    env -u VERBOSE "$@" >"$log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        _verbose_replay_log "$log"
    fi
    return "$rc"
}

# Run a sub-command, capture combined output in RUN_OUTPUT; stream to stderr when --verbose.
# Sets: RUN_OUTPUT (combined stdout+stderr of the command)
RUN_OUTPUT=""

run_capture() {
    local log rc=0
    log=$(_mktmp)
    echo_cmd "$@"
    env -u VERBOSE "$@" >"$log" 2>&1 || rc=$?
    RUN_OUTPUT=$(cat "$log")
    if [ "$HARNESS_VERBOSE" = 1 ]; then
        printf '%s' "$RUN_OUTPUT" | verbose_lines
        verbose_cmd_close
    elif [ "$rc" -ne 0 ]; then
        _verbose_replay_log "$log"
    fi
    return "$rc"
}

# Describe a test before it runs: what is exercised and the pass criterion.
describe_test() {
    local what=$1 expect=${2:-}
    if [ "$USE_VISUAL" = 1 ]; then
        printf '%s  test:   %s%s\n' "$C_CYAN" "$what" "$C_RESET" >&2
        [ -z "$expect" ] || printf '%s  expect: %s%s\n' "$C_DIM" "$expect" "$C_RESET" >&2
    else
        printf '  test:   %s\n' "$what" >&2
        [ -z "$expect" ] || printf '  expect: %s\n' "$expect" >&2
    fi
}

PASS=0
FAIL=0
FAILED_LABELS=""

harness_reset() {
    PASS=0
    FAIL=0
    FAILED_LABELS=""
    _HARNESS_NL=0
}

harness_record() {
    local status=$1 label=$2 mark
    # shellcheck disable=SC2249
    case "$status" in
        pass)
            PASS=$((PASS + 1))
            if [ "$USE_VISUAL" = 1 ]; then mark='✅'; else mark='[PASS]'; fi
            printf '%s%s%s %s%s%s\n' "$C_GREEN" "$mark" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" >&2
            ;;
        fail)
            FAIL=$((FAIL + 1))
            if [ "$USE_VISUAL" = 1 ]; then
                FAILED_LABELS="${FAILED_LABELS}
❌ ${label}"
                mark='❌'
            else
                FAILED_LABELS="${FAILED_LABELS}
- ${label}"
                mark='[FAIL]'
            fi
            printf '%s%s%s %s%s%s\n' "$C_RED" "$mark" "$C_RESET" "$C_BOLD" "$label" "$C_RESET" >&2
            ;;
    esac
}

check() {
    local label=$1
    shift
    if run_q "$@"; then
        harness_record pass "$label"
        return 0
    fi
    harness_record fail "$label"
    return 1
}

parse_validate_cli() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --type) shift; TEST_TYPE="${1:-}" ;;
            --tier) shift; MODEL_TIER="${1:-}" ;;
            --model) shift; TARGET_MODEL="${1:-}" ;;
            --ref) shift; REF="${1:-}" ;;
            --no-build) RUN_BUILD=0 ;;
            --bench-mode) shift; BENCH_MODE="${1:-}" ;;
            --runs) shift; BENCH_RUNS="${1:-}" ;;
            --warmups) shift; BENCH_WARMUPS="${1:-}" ;;
            --bench-output) shift; BENCH_OUTPUT="${1:-}" ;;
            -h|--help)
                echo "Usage: $(basename "$0") [--type TYPE] [--tier smoke|full] [--model NAME] [--ref REF] [--no-build] [--bench-mode cold|warm] [--runs N] [--warmups N] [--bench-output PATH]"
                exit 0
                ;;
            *) die "unknown validation option for $(basename "$0"): $1" ;;
        esac
        shift
    done
    case "${BENCH_MODE:-cold}" in
        cold|warm) ;;
        *) die "invalid --bench-mode: ${BENCH_MODE} (expected cold|warm)" ;;
    esac
    if [ -n "${BENCH_RUNS:-}" ] && ! [[ "$BENCH_RUNS" =~ ^[0-9]+$ ]]; then
        die "invalid --runs: ${BENCH_RUNS} (expected a non-negative integer)"
    fi
    if [ -n "${BENCH_WARMUPS:-}" ] && ! [[ "$BENCH_WARMUPS" =~ ^[0-9]+$ ]]; then
        die "invalid --warmups: ${BENCH_WARMUPS} (expected a non-negative integer)"
    fi
}

harness_summary() {
    local total=$((PASS + FAIL)) header
    if [ "$USE_VISUAL" = 1 ]; then header='📋 Summary'; else header='Summary'; fi
    _harness_sep
    if [ "$USE_COLOR" = 1 ]; then
        printf '%s%s%s\n' "$C_CYAN" "$header" "$C_RESET" >&2
    else
        printf '==> %s\n' "$header" >&2
    fi
    if [ "$FAIL" -eq 0 ]; then
        if [ "$USE_VISUAL" = 1 ]; then
            printf '%s🎉 %s%d passed%s  (%d total)\n' "$C_GREEN" "$C_BOLD" "$PASS" "$C_RESET" "$total" >&2
        else
            printf '%s%d passed%s  (%d total)\n' "$C_GREEN" "$PASS" "$C_RESET" "$total" >&2
        fi
    else
        if [ "$USE_VISUAL" = 1 ]; then
            printf '%s✅ %d passed%s  %s❌ %d failed%s  (%d total)\n' \
                "$C_GREEN" "$PASS" "$C_RESET" "$C_RED" "$FAIL" "$C_RESET" "$total" >&2
            printf '\n%s⚠️  Failures:%s\n' "$C_YELLOW" "$C_RESET" >&2
        else
            printf '%d passed  %d failed  (%d total)\n' "$PASS" "$FAIL" "$total" >&2
            printf '\nFailures:\n' >&2
        fi
        printf '%s\n' "$FAILED_LABELS" >&2
    fi
    [ "$FAIL" -eq 0 ]
}

BENCH_ROWS=""
BENCH_SAMPLES=""

bench_reset() {
    BENCH_ROWS=""
    BENCH_SAMPLES=""
}

# Record a benchmark row. The classic table row (model, metric, value) is always
# kept; numeric values are additionally collected as raw observations (mode,
# model, metric, unit, value) for median/p95 statistics and the machine-readable
# artifact. Optional trailing args override the unit and mode; defaults are
# "s" and $BENCH_MODE (or "cold").
bench_row() {
    local model=$1 metric=$2 value=$3 unit=${4:-${BENCH_UNIT:-s}} mode=${5:-${BENCH_MODE:-cold}}
    BENCH_ROWS="${BENCH_ROWS}${model}	${metric}	${value}
"
    if [[ "$value" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        BENCH_SAMPLES="${BENCH_SAMPLES}${mode}	${model}	${metric}	${unit}	${value}
"
    fi
}

bench_warn() {
    printf 'WARN: %s\n' "$*" >&2
}

# Parse native perf lines from test-backend-ops perf output in RUN_OUTPUT:
#   "  MUL_MAT(PARAMS):  8 runs -  123.45 us/run - 2.10 MFLOP/run -  17.02 GFLOPS"
# Emits "LABEL<TAB>US[<TAB>GFLOPS]" per line (label keeps the op name and
# params; GFLOPS is normalized and omitted for bandwidth-only ops) to stdout.
parse_ggml_perf() {
    printf '%s\n' "$RUN_OUTPUT" | awk '
        BEGIN { scale["k"] = 1e-6; scale["M"] = 1e-3; scale["G"] = 1; scale["T"] = 1e3 }
        /us\/run/ {
            line = $0
            gsub(/\033\[[0-9;]*m/, "", line)
            sub(/^[[:space:]]*/, "", line)
            label = substr(line, 1, index(line, "):") + 1)
            n = split(line, f, /[[:space:]]+/)
            us = ""
            gf = ""
            for (i = 2; i <= n; i++) {
                if (f[i] == "us/run" && f[i - 1] ~ /^[0-9]+(\.[0-9]+)?$/) us = f[i - 1]
                if (f[i] ~ /^[kMGT]FLOPS$/ && f[i - 1] ~ /^[0-9]+(\.[0-9]+)?$/) {
                    gf = f[i - 1] * scale[substr(f[i], 1, 1)]
                }
            }
            if (us != "") print label "\t" us (gf != "" ? "\t" gf : "")
        }
    '
}

# Extract per-repetition t/s samples from llama-bench -o json output in
# RUN_OUTPUT; emits "<metric>\t<value>" lines on stdout and exits 1 when no JSON
# array parses.
parse_llama_bench_json() {
    local json_file
    json_file=$(_mktmp)
    printf '%s' "$RUN_OUTPUT" > "$json_file"
    python3 - "$json_file" << 'PY'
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

# Monotonic seconds from the shared benchmark core (stdlib-only timing helper).
benchmark_now() {
    python3 "$DIST_ROOT/scripts/benchmark.py" now
}

# Build the --meta JSON for benchmark.py aggregate (tool/ref/mode/runs/warmups
# plus host and architecture; observations inherit host/ref/arch from meta).
# When the harness runs with an injected ggml checkout it exports
# BENCH_GGML_SHA / BENCH_FORK_URL / BENCH_TOOL_REF, which are recorded on the
# artifact metadata so consumers can verify the exact source of each result.
bench_meta_json() {
    local tool=$1 ref=$2 mode=$3 runs=$4 warmups=$5
    python3 - "$tool" "$ref" "$mode" "$runs" "$warmups" "$(bench_host_line)" "$(uname -m 2>/dev/null || true)" <<'PY'
import json
import os
import sys

tool, ref, mode, runs, warmups, host, arch = sys.argv[1:]
meta = {
    "tool": tool,
    "ref": ref,
    "mode": mode,
    "runs": int(runs),
    "warmups": int(warmups),
    "host": host,
    "arch": arch,
}
for key, env_name in (
    ("ggml_sha", "BENCH_GGML_SHA"),
    ("fork_url", "BENCH_FORK_URL"),
    ("tool_ref", "BENCH_TOOL_REF"),
):
    value = os.environ.get(env_name, "")
    if value:
        meta[key] = value
print(json.dumps(meta, sort_keys=True, separators=(",", ":")))
PY
}

# Render deterministic median/p95 rows from an aggregate artifact (stdout).
bench_stats_table() {
    python3 - "$1" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    artifact = json.load(f)

rows = []
for s in artifact.get("series", []):
    rows.append(
        [
            s["model"],
            s["metric"],
            s["mode"],
            s["unit"],
            str(s["count"]),
            "n/a" if s["median"] is None else format(s["median"], ".3f"),
            "n/a" if s["p95"] is None else format(s["p95"], ".3f"),
            "valid" if s["valid"] else "invalid",
        ]
    )
if not rows:
    raise SystemExit(0)
header = ["model", "metric", "mode", "unit", "count", "median", "p95", "valid"]
all_rows = [header] + rows
widths = [max(len(row[i]) for row in all_rows) for i in range(len(header))]
for row in all_rows:
    print(" ".join(cell.ljust(widths[i]) for i, cell in enumerate(row)))
PY
}

bench_host_line() {
    local chip="" cores="" osver="" arch="" parts=()
    if command -v system_profiler >/dev/null 2>&1; then
        chip=$(system_profiler SPHardwareDataType 2>/dev/null \
            | awk -F': ' '/Chipset Model:|Processor Name:/ { sub(/^ +/, "", $2); print $2; exit }')
        cores=$(system_profiler SPDisplaysDataType 2>/dev/null \
            | awk -F': ' '/Total Number of Cores:/ { sub(/^ +/, "", $2); print $2; exit }')
    fi
    osver=$(sw_vers -productVersion 2>/dev/null || true)
    arch=$(uname -m 2>/dev/null || true)
    [ -n "$chip" ] && parts+=("$chip")
    [ -n "$cores" ] && parts+=("${cores} GPU cores")
    [ -n "$osver" ] && parts+=("macOS ${osver}")
    [ -n "$arch" ] && parts+=("$arch")
    if [ ${#parts[@]} -eq 0 ]; then
        printf 'unknown host'
        return 0
    fi
    local IFS=' · '
    printf '%s' "${parts[*]}"
}

# Print a commit-ready summary block to stdout (diagnostics stay on stderr):
# host/ref/date header, the classic model/metric/value table, and median/p95
# rows. Numeric samples are aggregated into a machine-readable artifact via
# benchmark.py; the artifact path is logged to stderr. Optional trailing flags:
# --mode, --runs, --warmups, --output. Failure semantics are unchanged: rows
# with n/a values do not fail the command; a run with no valid samples logs a
# warning and writes an artifact whose series are marked invalid.
bench_emit() {
    local tool=$1 ref=$2
    shift 2
    local mode=${BENCH_MODE:-cold} runs=${BENCH_RUNS:-1} warmups=${BENCH_WARMUPS:-0} output=${BENCH_OUTPUT:-}
    while [ $# -gt 0 ]; do
        case "$1" in
            --mode) shift; mode="${1:-$mode}" ;;
            --runs) shift; runs="${1:-$runs}" ;;
            --warmups) shift; warmups="${1:-$warmups}" ;;
            --output) shift; output="${1:-}" ;;
            *) die "unknown bench_emit option: $1" ;;
        esac
        shift
    done
    ref=$(short_ref "$ref")
    printf 'benchmark: %s @ %s\n' "$tool" "$ref"
    printf 'mode: %s (runs=%s warmups=%s)\n' "$mode" "$runs" "$warmups"
    printf 'host: %s\n' "$(bench_host_line)"
    printf 'date: %s\n\n' "$(date +%Y-%m-%d)"
    {
        printf 'model\tmetric\tvalue\n'
        printf '%s' "$BENCH_ROWS"
    } | column -t -s $'\t'
    if [ -n "$BENCH_SAMPLES" ]; then
        local artifact meta_json rc=0
        if [ -n "$output" ]; then
            artifact=$output
        else
            artifact=${BENCH_OUTPUT_DIR:-$VALIDATE_WORK/benchmarks}/${tool}-${ref//\//-}-${mode}-$(date +%Y-%m-%d).json
        fi
        mkdir -p "$(dirname "$artifact")"
        meta_json=$(bench_meta_json "$tool" "$ref" "$mode" "$runs" "$warmups")
        printf '%s' "$BENCH_SAMPLES" \
            | python3 "$DIST_ROOT/scripts/benchmark.py" aggregate --meta "$meta_json" >"$artifact" || rc=$?
        [ "$rc" -eq 0 ] || bench_warn "${tool}: no valid benchmark samples"
        log "benchmark artifact: ${artifact}"
        printf '\nmedian/p95\n'
        bench_stats_table "$artifact"
    fi
}

bench_preamble() {
    local tool=$1 run_build=${2:-1}
    phase "Benchmark ${tool}"
    if [ "$run_build" = 0 ]; then
        detail "mode: prebuilt → ${BIN_DIR}"
    else
        detail "mode: built → ${BIN_DIR}"
    fi
    command -v cmake >/dev/null || die "cmake not found"
    host_info
    if [ "$HARNESS_VERBOSE" = 1 ]; then
        verbose_section "GPU / system"
        gpu_report | verbose_lines
    fi
    hf_report_env
}

harness_file_size() {
    local f=$1
    [ -f "$f" ] || return 0
    du -h "$f" | awk '{print $1}'
}

# Always print a labeled file body to stderr (request/config dumps).
show_file() {
    local label=$1 file=$2
    [ -f "$file" ] || return 1
    if [ "$USE_COLOR" = 1 ]; then
        printf '%s  %s:%s\n' "$C_CYAN" "$label" "$C_RESET" >&2
    else
        printf '  %s:\n' "$label" >&2
    fi
    sed 's/^/    /' "$file" >&2
}

# Run mediacheck.py <kind> <file> [extra args...]; pass/fail with diagnostics.
_assert_media() {
    local label=$1 kind=$2 f=$3
    shift 3
    local out rc=0
    [ -f "$f" ] || {
        printf '  %s | missing %s\n' "$label" "$f" >&2
        return 1
    }
    echo_cmd python3 "$DIST_ROOT/scripts/mediacheck.py" "$kind" "$f" "$@"
    out=$(python3 "$DIST_ROOT/scripts/mediacheck.py" "$kind" "$f" "$@" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ]; then
        detail "$label | ok $(basename "$f") (${out//$'\n'/ })"
        return 0
    fi
    printf '  %s | %s\n' "$label" "$out" >&2
    return 1
}

assert_png() {
    local f=$1 w=$2 h=$3 min=${4:-1}
    _assert_media image png "$f" --width "$w" --height "$h" --min-bytes "$min"
}

assert_wav() {
    local f=$1 min_dur=${2:-0.1} rate=${3:-}
    local extra=()
    [ -z "$rate" ] || extra=(--rate "$rate")
    _assert_media audio wav "$f" --min-duration "$min_dur" --min-bytes 16000 ${extra[@]+"${extra[@]}"}
}

normalize_text() {
    tr '[:upper:]' '[:lower:]' \
        | tr -cs "[:alnum:]'" ' ' \
        | awk '{$1=$1; print}'
}

keywords_present() {
    local got=$1 expected=$2 word
    got=$(printf '%s' "$got" | normalize_text)
    for word in $expected; do
        case " $got " in
            *" $word "*) ;;
            *) return 1 ;;
        esac
    done
}

assert_metal_backend() {
    local output=$1 label=${2:-Metal backend}
    # Require the authoritative effective-backend field (e.g. "backend: MTL0"),
    # not a bare MTL<n> token anywhere in the output. Field name, value, and
    # surrounding whitespace are case-insensitive; CPU/Vulkan never match.
    if printf '%s\n' "$output" | grep -qiE '(^|[^[:alnum:]_])backend[[:space:]]*:[[:space:]]*MTL[0-9]+([^[:alnum:]]|$)'; then
        return 0
    fi
    printf '  %s | no Metal backend field (expected "backend: MTL<index>")\n' "$label" >&2
    printf '%s\n' "$output" | grep -iE 'backend|device|metal|vulkan|cpu' >&2 || true
    return 1
}

assert_files_equal() {
    local first=$1 second=$2 label=${3:-files}
    [ -f "$first" ] || { printf '  %s | missing %s\n' "$label" "$first" >&2; return 1; }
    [ -f "$second" ] || { printf '  %s | missing %s\n' "$label" "$second" >&2; return 1; }
    local first_hash second_hash
    if command -v shasum >/dev/null 2>&1; then
        first_hash=$(shasum -a 256 "$first" | awk '{print $1}')
        second_hash=$(shasum -a 256 "$second" | awk '{print $1}')
    else
        first_hash=$(sha256sum "$first" | awk '{print $1}')
        second_hash=$(sha256sum "$second" | awk '{print $1}')
    fi
    if [ "$first_hash" = "$second_hash" ]; then
        return 0
    fi
    printf '  %s | SHA-256 mismatch\n    %s: %s\n    %s: %s\n' \
        "$label" "$first" "$first_hash" "$second" "$second_hash" >&2
    return 1
}

# All manifest reads funnel through scripts/manifest_cli.py (single reader).
manifest_query() {
    MANIFEST="$MANIFEST" python3 "$DIST_ROOT/scripts/manifest_cli.py" "$@"
}

manifest_get() {
    manifest_query get "$1"
}

manifest_repo_field() {
    manifest_query repo-field "$1" "$2"
}

manifest_tool_field() {
    manifest_query tool-field "$1" "$2"
}

manifest_tools() {
    manifest_query tools
}

tools_usage() {
    manifest_tools | awk 'BEGIN{f=1}{if(!f)printf ", "; printf "%s",$0; f=0}'
}

manifest_models() {
    manifest_query models "$1" "$2"
}

manifest_hf_files() {
    manifest_query hf-files "$1" "$2"
}

manifest_hf_sha256() {
    manifest_query hf-sha256 "$1" "$2" "$3" "$4"
}

manifest_model_encoders() {
    manifest_query model-encoders "$1" "$2" "$3"
}

require_version() {
    [ -n "${VERSION:-}" ] || die "VERSION not set (export VERSION=vYY.M.BUILD or pass --version)"
}

ncpu() {
    sysctl -n hw.ncpu 2>/dev/null || echo 8
}

# Abbreviate 40-char hex SHAs for display; branches/tags pass through unchanged.
short_ref() {
    local ref=$1 len=${2:-12}
    if [ ${#ref} -eq 40 ]; then
        case "$ref" in
            *[!0-9a-f]*) printf '%s' "$ref" ;;
            *) printf '%s' "${ref:0:len}" ;;
        esac
    else
        printf '%s' "$ref"
    fi
}

# Resolve any ref (tag, branch, SHA) to a commit SHA via ls-remote.
# Returns empty string if unresolvable.
resolve_remote_ref() {
    local url=$1 ref=$2 sha=""
    # Annotated tag dereference
    sha=$(git ls-remote --tags "$url" "refs/tags/${ref}^{}" 2>/dev/null | awk '{print $1}') || true
    # Lightweight tag
    [ -n "$sha" ] || sha=$(git ls-remote --tags "$url" "refs/tags/${ref}" 2>/dev/null | awk '{print $1}') || true
    # Branch
    [ -n "$sha" ] || sha=$(git ls-remote "$url" "refs/heads/${ref}" 2>/dev/null | awk '{print $1}') || true
    # Raw ref / SHA prefix (ls-remote matches full SHAs)
    [ -n "$sha" ] || sha=$(git ls-remote "$url" "${ref}" 2>/dev/null | awk '{print $1}') || true
    printf '%s' "$sha"
}

gpu_report() {
    if command -v system_profiler >/dev/null 2>&1; then
        system_profiler SPDisplaysDataType 2>/dev/null \
            | grep -E 'Chipset Model|Vendor|Metal|VRAM|Total Number of Cores' || true
    fi
    sw_vers 2>/dev/null || true
}

host_info() {
    [ "${HOST_INFO_SUPPRESS:-0}" = 1 ] && return 0
    local cpu="" ram="" osver="" arch=""
    local cores_logical="" cores_physical="" gpu_model="" gpu_cores=""
    local cpu_line="" gpu_line="" os_line=""

    _host_row() {
        local key=$1 value=$2
        [ -n "$value" ] || return 0
        if [ "$USE_COLOR" = 1 ]; then
            printf '%s  %-3s%s | %s\n' "$C_CYAN" "$key" "$C_RESET" "$value" >&2
        else
            printf '  %-3s | %s\n' "$key" "$value" >&2
        fi
    }

    # CPU info (Intel brand string or Apple Silicon chip)
    if command -v sysctl >/dev/null 2>&1; then
        cpu=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)
    fi
    if [ -z "$cpu" ] && command -v system_profiler >/dev/null 2>&1; then
        cpu=$(system_profiler SPHardwareDataType 2>/dev/null \
            | awk -F': ' '/Chipset Model:|Processor Name:/ { sub(/^ +/, "", $2); print $2; exit }' || true)
    fi

    # CPU core counts (logical and physical)
    if command -v sysctl >/dev/null 2>&1; then
        cores_logical=$(sysctl -n hw.ncpu 2>/dev/null || true)
        cores_physical=$(sysctl -n hw.physicalcpu 2>/dev/null || true)
    fi

    # RAM in GB
    if command -v sysctl >/dev/null 2>&1; then
        local mem_bytes
        mem_bytes=$(sysctl -n hw.memsize 2>/dev/null || true)
        if [ -n "$mem_bytes" ]; then
            ram=$((mem_bytes / 1024 / 1024 / 1024))
        fi
    fi

    # GPU info (model and core count)
    if command -v system_profiler >/dev/null 2>&1; then
        gpu_model=$(system_profiler SPDisplaysDataType 2>/dev/null \
            | awk -F': ' '/Chipset Model:/ { sub(/^ +/, "", $2); print $2; exit }' || true)
        gpu_cores=$(system_profiler SPDisplaysDataType 2>/dev/null \
            | awk -F': ' '/Total Number of Cores:/ { sub(/^ +/, "", $2); print $2; exit }' || true)
    fi

    # macOS version and architecture
    osver=$(sw_vers -productVersion 2>/dev/null || true)
    arch=$(uname -m 2>/dev/null || true)

    if [ -z "$cpu" ] && [ -z "$ram" ] && [ -z "$gpu_model" ] && [ -z "$osver" ] && [ -z "$arch" ]; then
        log "host | unknown hardware"
        return 0
    fi

    if [ -n "$cpu" ]; then
        if [ -n "$cores_logical" ] && [ "$cores_logical" != "$cores_physical" ] && [ -n "$cores_physical" ]; then
            cpu_line="${cpu} (${cores_physical}p/${cores_logical}l)"
        elif [ -n "$cores_logical" ]; then
            cpu_line="${cpu} (${cores_logical}c)"
        else
            cpu_line="$cpu"
        fi
    fi

    if [ -n "$gpu_model" ]; then
        if [ -n "$gpu_cores" ]; then
            gpu_line="${gpu_model} (${gpu_cores}c)"
        else
            gpu_line="$gpu_model"
        fi
    fi

    if [ -n "$osver" ] && [ -n "$arch" ]; then
        os_line="macOS ${osver} (${arch})"
    elif [ -n "$osver" ]; then
        os_line="macOS ${osver}"
    else
        os_line="$arch"
    fi

    phase "Host"
    _host_row CPU "$cpu_line"
    _host_row RAM "${ram:+${ram} GB}"
    _host_row GPU "$gpu_line"
    _host_row OS "$os_line"
}

brew_prefix() {
    local pkg=$1
    if ! brew list "$pkg" >/dev/null 2>&1; then
        die "brew package not found: $pkg (install with: brew install $pkg)"
    fi
    brew --prefix "$pkg" 2>/dev/null
}

cmake_prefix_args() {
    local paths=()
    local dep
    for dep in "$@"; do
        [ -n "$dep" ] || continue
        paths+=("$(brew_prefix "$dep")")
    done
    if [ ${#paths[@]} -eq 0 ]; then
        return 0
    fi
    local sep=:
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) sep=';' ;;
        *) ;;
    esac
    local joined
    joined=$(IFS="$sep"; echo "${paths[*]}")
    printf '%s\n' "-DCMAKE_PREFIX_PATH=$joined"
}

# Enable ccache in the current shell. Returns 0 when ccache is active.
cmake_ccache_init() {
    command -v ccache >/dev/null 2>&1 || return 1
    : "${CCACHE_DIR:=${DIST_ROOT}/.ccache}"
    export CCACHE_DIR
    : "${CCACHE_BASEDIR:=${DIST_ROOT}}"
    export CCACHE_BASEDIR
    return 0
}

# Emit -D launcher flags for cmake (call cmake_ccache_init in the current shell first).
cmake_ccache_args() {
    printf '%s\n' \
        -DCMAKE_C_COMPILER_LAUNCHER=ccache \
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
}

ensure_brew_deps() {
    local dep
    for dep in "$@"; do
        [ -n "$dep" ] || continue
        brew_prefix "$dep" >/dev/null
    done
}

_clone_repo_die() {
    local dest=$1 action=$2
    local tool_hint
    tool_hint=$(basename "$dest")
    die "git ${action} failed in ${dest} (try: dist.sh validate ${tool_hint} --clean)"
}

# Fetch a specific ref as shallow history first; fall back to full fetch when necessary.
_clone_repo_fetch_ref() {
    local url=$1 ref=$2 dest=$3
    run_q git -C "$dest" remote set-url origin "$url" || true
    if run_q git -C "$dest" fetch --depth=1 --no-tags origin "$ref"; then
        return 0
    fi
    detail "source | shallow fetch failed, retrying full fetch for ${ref}"
    run_q git -C "$dest" fetch --all --tags
}

# Sync an existing checkout to <ref> (fetch, discard local/untracked changes, checkout).
_clone_repo_sync() {
    local url=$1 ref=$2 dest=$3
    detail "source | fetch ${url} @ ${ref}"
    _clone_repo_fetch_ref "$url" "$ref" "$dest" \
        || _clone_repo_die "$dest" "fetch"
    run_q git -C "$dest" reset --hard \
        || _clone_repo_die "$dest" "reset"
    run_q git -C "$dest" clean -fdx \
        || _clone_repo_die "$dest" "clean"
    run_q git -C "$dest" checkout -f FETCH_HEAD \
        || _clone_repo_die "$dest" "checkout $(short_ref "$ref")"
}

# Idempotent clone: reuse checkout at ref, fetch+checkout when ref differs.
clone_repo() {
    local url=$1 ref=$2 dest=$3
    local head

    if [ -d "$dest/.git" ]; then
        head=$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)
        if [ "$head" = "$ref" ]; then
            detail "source | reuse ${dest} @ $(short_ref "$ref")"
            return 0
        fi
        phase "Update source @ $(short_ref "$ref")"
        _clone_repo_sync "$url" "$ref" "$dest"
        return 0
    fi

    phase "Clone source @ $(short_ref "$ref")"
    detail "source | clone ${url}"
    rm -rf "$dest"
    if [ "$HARNESS_VERBOSE" = 1 ]; then
        verbose_cmd git clone --depth=1 --no-single-branch --filter=blob:none --progress "$url" "$dest" \
            || _clone_repo_die "$dest" "clone"
    else
        run_q git clone --depth=1 --no-single-branch --filter=blob:none "$url" "$dest" \
            || _clone_repo_die "$dest" "clone"
    fi
    _clone_repo_fetch_ref "$url" "$ref" "$dest" \
        || _clone_repo_die "$dest" "fetch"
    run_q git -C "$dest" checkout -f FETCH_HEAD \
        || _clone_repo_die "$dest" "checkout $(short_ref "$ref")"
}

repo_source_ref() {
    local repo_key=$1 override=${2:-}
    if [ -n "$override" ]; then
        printf '%s' "$override"
    elif [ "$repo_key" = ggml ]; then
        manifest_repo_field "$repo_key" branch
    else
        manifest_repo_field "$repo_key" upstream_ref
    fi
}

repo_source_url() {
    local repo_key=$1
    if [ "$repo_key" = ggml ]; then
        manifest_repo_field "$repo_key" url
    else
        manifest_repo_field "$repo_key" upstream_url
    fi
}

tool_source_ref() {
    local tool=$1 override=${2:-} repo_key
    repo_key=$(manifest_tool_field "$tool" repo)
    repo_source_ref "$repo_key" "$override"
}

apply_repo_patches() {
    local repo_key=$1 repo_dir=$2 patches_str patch_path full_path patch_file
    patches_str=$(manifest_query repo-patches "$repo_key")
    [ -n "$patches_str" ] || return 0

    phase "Apply patches: ${repo_key}"
    while IFS= read -r patch_path; do
        [ -n "$patch_path" ] || continue
        full_path="$DIST_ROOT/$patch_path"
        patch_file=$(basename "$patch_path")
        [ -f "$full_path" ] || die "patch file not found for ${repo_key}: ${patch_path}"

        if git -C "$repo_dir" apply --reverse --check "$full_path" >/dev/null 2>&1; then
            detail "patch | skip ${patch_file} (already applied)"
            continue
        fi
        detail "patch | apply ${patch_file}"
        run_q git -C "$repo_dir" apply "$full_path" \
            || die "failed to apply ${patch_path} to ${repo_key}"
    done <<< "$patches_str"
}

prepare_ggml_source() {
    local dest=$1 override=${2:-}
    local repo_url repo_ref source_real dest_real

    if [ -n "${GGML_SOURCE_DIR:-}" ]; then
        [ -d "$GGML_SOURCE_DIR" ] || die "GGML_SOURCE_DIR does not exist: $GGML_SOURCE_DIR"
        source_real=$(cd "$GGML_SOURCE_DIR" && pwd -P)
        dest_real=
        [ ! -d "$dest" ] || dest_real=$(cd "$dest" && pwd -P)
        phase "Source: ggml @ reconciled"
        if [ "$source_real" = "$dest_real" ]; then
            detail "source | reuse ${dest}"
            return 0
        fi
        rm -rf "${dest:?}"
        mkdir -p "$(dirname "$dest")"
        # a local checkout's in-tree build dirs hold a CMakeCache tied to that checkout's path
        rsync -a --exclude='.git' --exclude='.git/' --exclude='/build/' --exclude='/build-*/' "$GGML_SOURCE_DIR/" "$dest/"
        return 0
    fi

    repo_url=$(repo_source_url ggml)
    repo_ref=$(repo_source_ref ggml "$override")
    phase "Source: ggml @ $(short_ref "$repo_ref")"
    clone_repo "$repo_url" "$repo_ref" "$dest"
}

repo_ggml_path() {
    local repo_key=$1 ggml_path
    ggml_path=$(manifest_repo_field "$repo_key" ggml_path)
    printf '%s' "${ggml_path:-ggml}"
}

normalize_repo_path() {
    local path=$1
    while [ "${path#./}" != "$path" ]; do
        path=${path#./}
    done
    while [ "${path%/}" != "$path" ]; do
        path=${path%/}
    done
    printf '%s' "$path"
}

init_app_submodules() {
    local repo_key=$1 repo_dir=$2 ggml_path=$3
    local key path normalized_path normalized_ggml
    local -a submodule_paths=()

    [ -f "$repo_dir/.gitmodules" ] || return 0
    normalized_ggml=$(normalize_repo_path "$ggml_path")

    while read -r key path; do
        [ -n "$key" ] && [ -n "$path" ] || continue
        normalized_path=$(normalize_repo_path "$path")
        [ "$normalized_path" != "$normalized_ggml" ] || continue
        submodule_paths+=("$normalized_path")
    done < <(git -C "$repo_dir" config -f .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null || true)

    [ "${#submodule_paths[@]}" -gt 0 ] || return 0
    phase "Submodules: ${repo_key}"
    run_q git -C "$repo_dir" submodule update --init --recursive -- "${submodule_paths[@]}" \
        || _clone_repo_die "$repo_dir" "submodule update"
}

inject_ggml_source() {
    local repo_key=$1 repo_dir=$2 ggml_dir=$3
    local ggml_path target_dir
    ggml_path=$(repo_ggml_path "$repo_key")
    target_dir="$repo_dir/$ggml_path"

    phase "Inject ggml: ${repo_key} -> ${ggml_path}"
    rm -rf "${target_dir:?}"
    mkdir -p "$(dirname "$target_dir")"
    rsync -a --exclude='.git' --exclude='.git/' "$ggml_dir/" "$target_dir/"
}

prepare_tool_source() {
    local tool=$1 dest=$2 ref_override=${3:-}
    local repo_key repo_url repo_ref ggml_dir ggml_path
    repo_key=$(manifest_tool_field "$tool" repo)

    if [ "$repo_key" = ggml ]; then
        prepare_ggml_source "$dest" "$ref_override"
        return 0
    fi

    repo_url=$(repo_source_url "$repo_key")
    repo_ref=$(repo_source_ref "$repo_key" "$ref_override")
    ggml_path=$(repo_ggml_path "$repo_key")

    phase "Source: ${tool} @ $(short_ref "$repo_ref")"
    clone_repo "$repo_url" "$repo_ref" "$dest"
    init_app_submodules "$repo_key" "$dest" "$ggml_path"
    apply_repo_patches "$repo_key" "$dest"

    ggml_dir="${dest}.ggml"
    prepare_ggml_source "$ggml_dir"
    inject_ggml_source "$repo_key" "$dest" "$ggml_dir"
}

# Ephemeral work dir for release builds.
work_dir() {
    local name=$1
    mktemp -d "${TMPDIR:-/tmp}/ggml-metal-dist-${name}.XXXXXX"
}

# Stable gitignored checkout dir for validation.
VALIDATE_WORK=${VALIDATE_WORK:-$DIST_ROOT/scripts/validate/work}
ARTIFACTS_DIR=${ARTIFACTS_DIR:-$VALIDATE_WORK/artifacts}
tool_work_dir() {
    printf '%s/%s' "$VALIDATE_WORK" "$1"
}

clean_tool_work() {
    local tool=$1
    detail "clean | removing $(tool_work_dir "$tool")"
    rm -rf "$(tool_work_dir "$tool")"
}

# All-tools validation footer.
harness_all_done() {
    local failed=$1
    if [ "$failed" -eq 0 ]; then
        if [ "$USE_VISUAL" = 1 ]; then
            phase "All tools passed 🎉"
        else
            phase "All tools passed"
        fi
    fi
}

sha256_file() {
    local file=$1
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        sha256sum "$file" | awk '{print $1}'
    fi
}

codesign_binaries() {
    local dir=$1
    find "$dir" -type f \( -perm +111 -o -name '*.dylib' \) -print0 \
        | while IFS= read -r -d '' f; do
            if file "$f" | grep -q 'Mach-O'; then
                codesign -s - --force "$f" 2>/dev/null || true
            fi
        done
}

audit_no_vendored_deps() {
    # Fail if runtime deps (openssl, sdl2, …) were copied into the tarball lib/.
    # Linking against brew paths via otool is expected and correct.
    local stage=$1
    shift
    local pkg patterns pat
    [ -d "$stage/lib" ] || return 0
    for pkg in "$@"; do
        [ -n "$pkg" ] || continue
        case "$pkg" in
            openssl@3) patterns="libssl libcrypto" ;;
            sdl2) patterns="libSDL2" ;;
            *) patterns="" ;;
        esac
        for pat in $patterns; do
            if find "$stage/lib" -maxdepth 1 -name "${pat}*" -print -quit | grep -q .; then
                die "vendored $pkg ($pat*) in $stage/lib — use depends_on, do not bundle"
            fi
        done
    done
}

audit_system_linkage() {
    # A tool with no depends_on ships to machines without Homebrew, so its binaries
    # may link only macOS libraries and their own package.
    local stage=$1 bad
    bad=$(find "$stage" -type f \( -perm +111 -o -name '*.dylib' \) -print0 \
        | while IFS= read -r -d '' f; do
            file "$f" | grep -q 'Mach-O' || continue
            otool -L "$f" | tail -n +2 | awk '{print $1}' \
                | grep -vE '^(/usr/lib/|/System/Library/|@rpath/|@loader_path/|@executable_path/)' \
                | sed "s|^|${f#"$stage"/}: |" || true
        done)
    [ -z "$bad" ] || die "non-system linkage in $stage:
$bad"
}

# The licenses of the tool and of the components built into it (ggml and the vendored sources) go to the
# archive root: LICENSE for the tool, LICENSE-<component> for the others. Homebrew installs them from there.
stage_licenses() {
    local src=$1 stage=$2 f dir name dest n
    for f in "$src"/LICENSE "$src"/LICENSE.* "$src"/LICENSE-* "$src"/COPYING; do
        [ -f "$f" ] || continue
        cp "$f" "$stage/LICENSE"
        break
    done
    [ -f "$stage/LICENSE" ] || die "no license file at the top of $src"

    while IFS= read -r f; do
        dir=$(dirname "${f#"$src"/}")
        case $(basename "$f") in
            LICENSE-*) name=$(basename "$f") ;;
            LICENSE.*.*) name=$(basename "$f"); name=LICENSE-${name#LICENSE.}; name=${name%.*} ;;
            *) name=LICENSE-$(basename "$dir") ;;
        esac
        dest=$stage/$name
        n=2
        while [ -e "$dest" ]; do
            dest=$stage/$name-$n
            n=$((n + 1))
        done
        cp "$f" "$dest"
    done < <(find "$src" -mindepth 2 -maxdepth 3 -type f \
        \( -iname 'LICENSE*' -o -iname 'LICENCE*' -o -iname 'COPYING*' -o -iname 'NOTICE*' \) \
        ! -iname '*.cmake' ! -iname '*.py' \
        ! -path "$src/build/*" ! -path '*/.git/*' ! -path '*/tests/*' ! -path '*/test/*' \
        ! -path '*/docs/*' ! -path '*/examples/*' ! -path '*/gguf-py/*' | sort)
}

hf_cli() {
    if command -v hf >/dev/null 2>&1; then
        printf '%s\n' hf
    elif command -v huggingface-cli >/dev/null 2>&1; then
        printf '%s\n' huggingface-cli
    elif command -v uvx >/dev/null 2>&1; then
        printf '%s\n' uvx --from huggingface-hub hf
    else
        die "Hugging Face CLI not found (install hf or uvx)"
    fi
}

# Resolve the Hugging Face hub cache directory from env (see dist.sh validate --help).
hf_cache_dir() {
    if [ -n "${HF_HUB_CACHE:-}" ]; then
        printf '%s' "$HF_HUB_CACHE"
    elif [ -n "${HUGGINGFACE_HUB_CACHE:-}" ]; then
        printf '%s' "$HUGGINGFACE_HUB_CACHE"
    elif [ -n "${HF_HOME:-}" ]; then
        printf '%s/hub' "$HF_HOME"
    else
        printf '%s/.cache/huggingface/hub' "${HOME}"
    fi
}

# Normalize HF_* env vars for huggingface_hub and child processes.
hf_init_env() {
    if [ -n "${HF_HUB_CACHE:-}" ]; then
        export HF_HUB_CACHE
        export HUGGINGFACE_HUB_CACHE="$HF_HUB_CACHE"
    elif [ -n "${HUGGINGFACE_HUB_CACHE:-}" ]; then
        export HF_HUB_CACHE="$HUGGINGFACE_HUB_CACHE"
        export HUGGINGFACE_HUB_CACHE
    elif [ -n "${HF_HOME:-}" ]; then
        export HF_HUB_CACHE="${HF_HOME}/hub"
        export HUGGINGFACE_HUB_CACHE="$HF_HUB_CACHE"
    fi
    if [ -n "${HF_HOME:-}" ]; then
        export HF_HOME
    fi
    if [ -n "${HF_TOKEN:-}" ]; then
        export HUGGINGFACE_HUB_TOKEN="$HF_TOKEN"
    elif [ -n "${HUGGINGFACE_HUB_TOKEN:-}" ]; then
        export HF_TOKEN="$HUGGINGFACE_HUB_TOKEN"
    fi
    : "${HF_HUB_DISABLE_PROGRESS_BARS:=1}"
    export HF_HUB_DISABLE_PROGRESS_BARS
    if [ -z "${HF_HUB_VERBOSITY:-}" ]; then
        if [ "${HARNESS_VERBOSE:-0}" = 1 ]; then
            export HF_HUB_VERBOSITY=warning
        else
            export HF_HUB_VERBOSITY=error
        fi
    fi
}

hf_report_env() {
    hf_init_env
    detail "huggingface | cache=$(hf_cache_dir)"
    if [ -n "${HF_HOME:-}" ]; then
        detail "huggingface | HF_HOME=${HF_HOME}"
    fi
    if [ -n "${HF_TOKEN:-}${HUGGINGFACE_HUB_TOKEN:-}" ]; then
        detail "huggingface | auth token set"
    fi
}

_hf_repo_cache_dir() {
    local cache=$1 repo=$2 repo_name
    repo_name=${repo//\//--}
    repo_name=${repo_name//:/--}
    printf '%s/models--%s' "$cache" "$repo_name"
}

# Return a cached snapshot path when the file is already present locally.
_hf_find_cached() {
    local cache=$1 repo=$2 find_pat=$3
    local repo_cache cached
    repo_cache=$(_hf_repo_cache_dir "$cache" "$repo")
    [ -d "$repo_cache/snapshots" ] || return 1
    cached=$(find -L "$repo_cache/snapshots" -type f -iname "$find_pat" 2>/dev/null | sort | head -n1)
    [ -n "$cached" ] && [ -f "$cached" ] || return 1
    printf '%s' "$cached"
}

_hf_find_cached_matching() {
    local cache=$1 repo=$2 find_pat=$3 expected=$4
    local repo_cache cached
    repo_cache=$(_hf_repo_cache_dir "$cache" "$repo")
    [ -d "$repo_cache/snapshots" ] || return 1
    while IFS= read -r cached; do
        [ -f "$cached" ] || continue
        if verify_file_sha256 "$cached" "$expected" 1; then
            printf '%s' "$cached"
            return 0
        fi
    done < <(find -L "$repo_cache/snapshots" -type f -iname "$find_pat" 2>/dev/null | sort)
    return 1
}

# Parse hf/huggingface-cli download stdout (quiet, agent, or human formats).
_hf_parse_download_path() {
    local raw=$1 line
    raw=$(printf '%s' "$raw" | tr -d '\r')
    line=$(printf '%s\n' "$raw" | grep -E '^[[:space:]]*(path|file):[[:space:]]+' | tail -n1)
    if [ -n "$line" ]; then
        line=${line#"${line%%[![:space:]]*}"}
        line=${line#path:}
        line=${line#file:}
        line=${line#"${line%%[![:space:]]*}"}
        printf '%s' "$line"
        return 0
    fi
    line=$(printf '%s\n' "$raw" | grep -E '^(path|file)=' | tail -n1)
    # shellcheck disable=SC2249
    case "$line" in
        path=*|file=*)
            printf '%s' "${line#*=}"
            return 0
            ;;
    esac
    line=$(printf '%s\n' "$raw" | sed '/^[[:space:]]*$/d' | tail -n1)
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || return 1
    printf '%s' "$line"
}

# Verify a downloaded/cache file when the manifest declares a digest.
verify_file_sha256() {
    local file=$1 expected=${2:-} quiet=${3:-0} actual
    [ -n "$expected" ] || return 0
    if command -v shasum >/dev/null 2>&1; then
        actual=$(shasum -a 256 "$file" | awk '{print $1}')
    else
        actual=$(sha256sum "$file" | awk '{print $1}')
    fi
    if [ "$actual" = "$expected" ]; then
        return 0
    fi
    if [ "$quiet" != 1 ]; then
        printf '  sha256 mismatch | %s\n    expected: %s\n    actual:   %s\n' \
            "$file" "$expected" "$actual" >&2
    fi
    return 1
}

# Download a single file matching <pattern> from a Hugging Face repo.
# Sets: HF_FILE (absolute path to the downloaded/cached file)
hf_fetch() {
    local repo=$1 pattern=$2 find_glob=${3:-} expected_sha256=${4:-}
    local cache out find_pat dl_args=() dl_log rc=0 cached hf_cmd=()
    hf_init_env
    while IFS= read -r arg; do
        hf_cmd+=("$arg")
    done < <(hf_cli)
    cache=$(hf_cache_dir)
    # find -iname matches basenames only, so a pattern's directory part is dropped
    find_pat=${find_glob:-$pattern}
    find_pat=${find_pat##*/}
    detail "hf | ${repo} ← ${pattern}"
    detail "hf | cache ${cache}"
    if [ -n "$expected_sha256" ]; then
        cached=$(_hf_find_cached_matching "$cache" "$repo" "$find_pat" "$expected_sha256") || true
    else
        cached=$(_hf_find_cached "$cache" "$repo" "$find_pat") || true
    fi
    if [ -n "$cached" ]; then
        HF_FILE=$cached
        verify_file_sha256 "$HF_FILE" "$expected_sha256" || return 1
        detail "hf | cached $(basename "$HF_FILE") ($(harness_file_size "$HF_FILE")) @ ${HF_FILE}"
        return 0
    fi
    dl_args=(download "$repo" --cache-dir "$cache")
    # Literal filenames download directly; globs use --include + snapshot dir.
    case "$pattern" in
        *'?'*|*'*'*) dl_args+=(--include "$pattern") ;;
        *) dl_args+=("$pattern") ;;
    esac
    detail "hf | downloading ${repo} ← ${pattern} (large files may take several minutes)"
    dl_log=$(_mktmp)
    echo_cmd "${hf_cmd[@]}" "${dl_args[@]}"
    # Stream progress to stderr; do not use -q or HF_HUB_DISABLE_PROGRESS_BARS here.
    local rc=0
    if [ "$HARNESS_VERBOSE" = 1 ]; then
        HF_HUB_DISABLE_PROGRESS_BARS=0 "${hf_cmd[@]}" "${dl_args[@]}" 2>&1 | tee "$dl_log" >&2 || true
        rc=${PIPESTATUS[0]}
    else
        HF_HUB_DISABLE_PROGRESS_BARS=0 "${hf_cmd[@]}" "${dl_args[@]}" >"$dl_log" 2>&1 || rc=$?
    fi
    if [ "$HARNESS_VERBOSE" = 1 ]; then
        verbose_cmd_close
    elif [ "$rc" -ne 0 ]; then
        _verbose_replay_log "$dl_log"
    fi
    out=$(cat "$dl_log")
    if [ "$rc" -ne 0 ]; then
        detail "hf | download failed: ${repo}/${pattern}"
        return 1
    fi
    if ! out=$(_hf_parse_download_path "$out"); then
        detail "hf | could not parse download path: ${repo}/${pattern}"
        return 1
    fi
    if [ -f "$out" ]; then
        HF_FILE="$out"
    else
        HF_FILE=$(find -L "$out" -type f -iname "$find_pat" 2>/dev/null | sort | head -n1)
    fi
    if [ -n "$HF_FILE" ] && [ -f "$HF_FILE" ]; then
        verify_file_sha256 "$HF_FILE" "$expected_sha256" || return 1
        detail "hf | ready $(basename "$HF_FILE") ($(harness_file_size "$HF_FILE")) @ ${HF_FILE}"
        return 0
    fi
    detail "hf | could not resolve: ${repo}/${pattern} (from ${out})"
    return 1
}

# GGUF convenience wrapper: resolves to a *.gguf inside the repo.
# Sets: GGUF_PATH (absolute path to the .gguf file)
resolve_hf_gguf() {
    local repo=$1 pattern=$2
    # Use the manifest pattern for cache/find (not '*.gguf' — that hits the wrong quant).
    hf_fetch "$repo" "$pattern" "$pattern" || return 1
    GGUF_PATH=$HF_FILE
}

# Clone tool source into the stable work dir when samples/assets are needed
# (e.g. prebuilt binaries without --src-dir). Returns work dir path on stdout.
ensure_source_tree() {
    local tool=$1 ref_override=${2:-}
    local work
    work=$(tool_work_dir "$tool")
    phase "Source: ${tool} (assets)"
    prepare_tool_source "$tool" "$work" "$ref_override"
    printf '%s' "$work"
}

build_tool() {
    local tool=$1 src=$2 build=$3
    local arch=${4:-} jobs=${5:-$(ncpu)}
    local cmake_flags_raw build_targets_raw depends_on_raw
    local -a CMAKE_FLAGS=() BUILD_TARGETS=() DEPENDS_ON=() PREFIX_ARGS=() CCACHE_ARGS=()
    local -a ARCH_ARGS=()

    cmake_flags_raw=$(manifest_tool_field "$tool" cmake_flags)
    build_targets_raw=$(manifest_tool_field "$tool" build_targets)
    depends_on_raw=$(manifest_tool_field "$tool" depends_on)

    [ -n "$cmake_flags_raw" ] && read -r -a CMAKE_FLAGS <<< "$cmake_flags_raw"
    [ -n "$build_targets_raw" ] && read -r -a BUILD_TARGETS <<< "$build_targets_raw"
    [ -n "$depends_on_raw" ] && read -r -a DEPENDS_ON <<< "$depends_on_raw"

    if [ "${#DEPENDS_ON[@]}" -gt 0 ]; then
        ensure_brew_deps "${DEPENDS_ON[@]}"
        while IFS= read -r arg; do
            [ -n "$arg" ] && PREFIX_ARGS+=("$arg")
        done < <(cmake_prefix_args "${DEPENDS_ON[@]}")
    else
        ensure_brew_deps
        while IFS= read -r arg; do
            [ -n "$arg" ] && PREFIX_ARGS+=("$arg")
        done < <(cmake_prefix_args)
    fi
    if cmake_ccache_init; then
        detail "build | ccache ${CCACHE_DIR}"
        while IFS= read -r arg; do
            [ -n "$arg" ] && CCACHE_ARGS+=("$arg")
        done < <(cmake_ccache_args)
    fi
    if [ -n "$arch" ]; then
        ARCH_ARGS=(-DCMAKE_OSX_ARCHITECTURES="$arch")
    fi
    # x86_64 binaries must run on every Intel Mac with macOS 26, not just the build host's CPU;
    # without GGML_NATIVE, ggml targets its AVX2/FMA/F16C baseline, which all of them have.
    if [ "${arch:-$(uname -m)}" = x86_64 ]; then
        ARCH_ARGS+=(-DGGML_NATIVE=OFF)
    fi
    detail "build | cmake configure → ${build}"
    run_q cmake -S "$src" -B "$build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
        ${CMAKE_FLAGS[@]+"${CMAKE_FLAGS[@]}"} \
        ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} \
        ${PREFIX_ARGS[@]+"${PREFIX_ARGS[@]}"} \
        ${CCACHE_ARGS[@]+"${CCACHE_ARGS[@]}"}
    if [ ${#BUILD_TARGETS[@]} -gt 0 ]; then
        detail "build | targets: ${BUILD_TARGETS[*]}"
        run_q cmake --build "$build" -j "$jobs" --target "${BUILD_TARGETS[@]}"
    else
        detail "build | all targets"
        run_q cmake --build "$build" -j "$jobs"
    fi
    detail "build | done ${build}/bin"
}

# True when every manifest-declared binary for <tool> exists in <dir>.
bins_present() {
    local tool=$1 dir=$2 b
    [ -d "$dir" ] || return 1
    for b in $(manifest_tool_field "$tool" binaries); do
        [ -n "$b" ] || continue
        [ -x "$dir/$b" ] || return 1
    done
    return 0
}

# Sets: BIN_DIR, BUILD_DIR, SRC_DIR (exported by caller after return)
setup_bin_dir() {
    local tool=$1 bin_dir=$2 src_dir=${3:-} build_dir=${4:-} ref_override=${5:-}
    local work

    if [ -n "$bin_dir" ]; then
        BIN_DIR=$bin_dir
        BUILD_DIR=${build_dir:-$(dirname "$bin_dir")}
        SRC_DIR=${src_dir:-$BUILD_DIR/..}
        phase "Prebuilt binaries"
        detail "setup | BIN_DIR=${BIN_DIR}"
        bins_present "$tool" "$BIN_DIR" || die "missing binaries in ${BIN_DIR}"
        return 0
    fi

    work=$(tool_work_dir "$tool")
    SRC_DIR=${src_dir:-$work}
    BUILD_DIR=${build_dir:-$SRC_DIR/build}
    BIN_DIR=$BUILD_DIR/bin

    prepare_tool_source "$tool" "$SRC_DIR" "$ref_override"

    phase "Build: ${tool}"
    # Same arch flag as `dist.sh build`, so validation and release compiles share ccache entries.
    build_tool "$tool" "$SRC_DIR" "$BUILD_DIR" "$(uname -m)"
}

harness_preamble() {
    local tool=$1 tier=$2 run_build=${3:-1}
    phase "Validate ${tool} (${tier})"
    if [ "$run_build" = 0 ]; then
        detail "mode: prebuilt → ${BIN_DIR}"
    else
        detail "mode: built → ${BIN_DIR}"
    fi
    command -v cmake >/dev/null || die "cmake not found"
    host_info
    if [ "$HARNESS_VERBOSE" = 1 ]; then
        verbose_section "GPU / system"
        gpu_report | verbose_lines
    fi
    hf_report_env
}

is_manifest_tool() {
    local tool=$1 tools
    tools=$(manifest_tools)
    grep -qxF "$tool" <<< "$tools"
}
