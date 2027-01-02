#!/usr/bin/env python3
"""Shared timing, sample statistics, and result serialization for benchmarks.

Stdlib-only core for performance benchmarking across manifest tools. Shell
adapters drive it through the CLI subcommands (``now``, ``stats``,
``aggregate``); unit tests in scripts/tests/test_benchmark.py exercise the
functions directly.

CLI:
    benchmark.py now                     # monotonic seconds (timing start/stop)
    benchmark.py stats [VALUE ...]       # strict validation + JSON summary
    benchmark.py aggregate [--meta JSON] # TSV samples on stdin -> JSON artifact
    benchmark.py ab RESULTS.jsonl        # A/B verdict table + ab.json beside the input

TSV sample rows for ``aggregate`` carry five tab-separated fields:
    mode<TAB>model<TAB>metric<TAB>unit<TAB>value
"""

from __future__ import annotations

import json
import math
import sys
import time
from collections.abc import Iterable, Sequence
from datetime import date, datetime, timezone
from pathlib import Path
from typing import Any, Callable, TextIO

SCHEMA = "ggml-metal-dist/benchmark/v2"
MODES = ("cold", "warm")
DIRECTIONS = ("higher", "lower")


def metric_direction(metric: str, unit: str) -> str:
    """Improvement direction for a series: ``higher`` for throughput and
    realtime metrics, ``lower`` for latencies. Units ``t/s`` (tokens per
    second), ``GFLOPS`` and ``GB/s`` and metric ``realtime`` are
    higher-better; everything else is lower-better. Recorded on every series
    so consumers never re-derive it.
    """
    if unit in ("t/s", "GFLOPS", "GB/s") or metric == "realtime":
        return "higher"
    return "lower"


class SampleError(ValueError):
    """A sample set is empty, non-numeric, or contains a non-finite value."""


# --- timing ---


def monotonic() -> float:
    """Seconds from an unspecified origin; never decreases within a process."""
    return time.monotonic()


def elapsed(start: float, end: float) -> float:
    """Seconds between two ``monotonic()`` readings; raises when end < start."""
    if end < start:
        raise ValueError(f"end ({end}) precedes start ({start})")
    return end - start


class Timer:
    """Monotonic stopwatch for a callable or a with-block.

    >>> with Timer() as t:
    ...     work()
    >>> seconds = t.elapsed
    >>> Timer().time(work)  # run and time any callable
    """

    def __init__(self, clock: Callable[[], float] = time.monotonic) -> None:
        self._clock = clock
        self._start: float | None = None

    def start(self) -> Timer:
        """Begin (or restart) timing; returns self for chaining."""
        self._start = self._clock()
        return self

    @property
    def elapsed(self) -> float:
        """Seconds since ``start()``; repeatable until ``stop()`` resets."""
        if self._start is None:
            raise RuntimeError("Timer is not running; call start() first")
        return self._clock() - self._start

    def stop(self) -> float:
        """Return elapsed seconds and reset the timer."""
        seconds = self.elapsed
        self._start = None
        return seconds

    def __enter__(self) -> Timer:
        return self.start()

    def __exit__(self, *exc_info: object) -> None:
        return None

    def time(self, fn: Callable[[], Any]) -> float:
        """Execute ``fn`` and return the elapsed seconds (monotonic)."""
        start = self._clock()
        fn()
        return self._clock() - start


# --- sample validation and statistics ---


def _as_float(value: Any) -> float:
    if isinstance(value, bool):
        raise SampleError(f"not a numeric sample: {value!r}")
    try:
        return float(value)
    except (TypeError, ValueError):
        raise SampleError(f"not a numeric sample: {value!r}") from None


def validate_samples(samples: Iterable[Any]) -> list[float]:
    """Return finite floats; raise SampleError when empty or any sample is bad.

    Accepts ints, floats, and numeric strings. Rejects bools, non-numeric
    values, NaN, and infinities.
    """
    converted = [_as_float(value) for value in samples]
    if not converted:
        raise SampleError("no samples provided")
    for value in converted:
        if not math.isfinite(value):
            raise SampleError(f"non-finite sample: {value!r}")
    return converted


def percentile(sorted_samples: Sequence[float], p: float) -> float:
    """Percentile with the documented linear-interpolation rule (R-7).

    With ``n`` values sorted ascending and ``p`` in [0, 100], the rank is
    ``p / 100 * (n - 1)`` and the result interpolates between the values at
    ``floor(rank)`` and ``ceil(rank)`` using the fractional part of the rank.
    This matches the numpy.percentile and Excel PERCENTILE.INC defaults; p50 is
    the conventional median. The input must already be sorted ascending.
    """
    n = len(sorted_samples)
    if n == 0:
        raise SampleError("cannot compute a percentile of an empty sample set")
    if not 0.0 <= p <= 100.0:
        raise ValueError(f"p must be within [0, 100], got {p!r}")
    if n == 1:
        return float(sorted_samples[0])
    rank = p / 100.0 * (n - 1)
    lower = math.floor(rank)
    upper = math.ceil(rank)
    fraction = rank - lower
    return float(sorted_samples[lower]) * (1.0 - fraction) + float(sorted_samples[upper]) * fraction


def summarize(samples: Iterable[Any]) -> dict[str, Any]:
    """Summary dict with count/min/max/median/p95 and validity.

    Lenient: never raises. ``valid`` is True only when at least one sample
    exists and every sample is a finite number. ``count`` then reports the
    usable samples and the statistics are None when ``valid`` is False.
    """
    values: list[float] = []
    rejected = 0
    for raw in samples:
        try:
            value = _as_float(raw)
        except SampleError:
            rejected += 1
            continue
        if not math.isfinite(value):
            rejected += 1
            continue
        values.append(value)
    if rejected == 0 and values:
        ordered = sorted(values)
        return {
            "count": len(values),
            "min": ordered[0],
            "max": ordered[-1],
            "median": percentile(ordered, 50.0),
            "p95": percentile(ordered, 95.0),
            "valid": True,
        }
    return {
        "count": len(values),
        "min": None,
        "max": None,
        "median": None,
        "p95": None,
        "valid": False,
    }


# --- normalized observations and serialization ---


def make_observation(
    *,
    tool: str,
    model: str,
    mode: str,
    metric: str,
    value: Any,
    unit: str = "s",
    sample_index: int = 0,
    host: str | None = None,
    ref: str | None = None,
    arch: str | None = None,
    run_date: str | None = None,
    workload: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Normalized observation record (JSON-compatible, stable key set).

    ``mode`` must be one of MODES. Optional host/ref/arch/workload metadata is
    included only when supplied; ``run_date`` defaults to today (ISO format).
    """
    if mode not in MODES:
        raise ValueError(f"mode must be one of {MODES}, got {mode!r}")
    observation: dict[str, Any] = {
        "tool": tool,
        "model": model,
        "mode": mode,
        "metric": metric,
        "value": _as_float(value),
        "unit": unit,
        "sample_index": int(sample_index),
        "date": run_date or date.today().isoformat(),
    }
    if host is not None:
        observation["host"] = host
    if ref is not None:
        observation["ref"] = ref
    if arch is not None:
        observation["arch"] = arch
    if workload is not None:
        observation["workload"] = workload
    return observation


def to_json(obj: Any) -> str:
    """Deterministic JSON: sorted keys and compact separators."""
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def to_jsonl(observations: Sequence[dict[str, Any]]) -> str:
    """One compact JSON record per observation, newline-terminated."""
    return "".join(to_json(obs) + "\n" for obs in observations)


def serialize_result(
    metadata: dict[str, Any], observations: Sequence[dict[str, Any]]
) -> dict[str, Any]:
    """Bundle metadata, observations, and per-series summaries into one artifact.

    Series are grouped by (model, metric, mode, unit) in first-seen order and
    summarized with ``summarize()``. The artifact is valid only when every
    series has valid samples.
    """
    series_values: dict[tuple[str, str, str, str], list[float]] = {}
    for obs in observations:
        key = (obs["model"], obs["metric"], obs["mode"], obs.get("unit", "s"))
        series_values.setdefault(key, []).append(obs["value"])
    series: list[dict[str, Any]] = []
    for (model, metric, mode, unit), values in series_values.items():
        summary = summarize(values)
        series.append(
            {
                "model": model,
                "metric": metric,
                "mode": mode,
                "unit": unit,
                "direction": metric_direction(metric, unit),
                "count": summary["count"],
                "min": summary["min"],
                "max": summary["max"],
                "median": summary["median"],
                "p95": summary["p95"],
                "valid": summary["valid"],
            }
        )
    return {
        "schema": SCHEMA,
        "metadata": dict(metadata),
        "observations": [dict(obs) for obs in observations],
        "series": series,
        "valid": bool(series) and all(s["valid"] for s in series),
    }


# --- A/B comparison ---

AB_FLOOR_PCT = 1.0
AB_SPREAD_FACTOR = 2.0


def _spread(values: Sequence[float], median: float) -> float:
    """Robust relative spread: MAD / |median| (0 when the median is 0)."""
    mad = summarize([abs(v - median) for v in values])["median"]
    return mad / abs(median) if median else 0.0


def ab_load(stream: TextIO) -> list[dict[str, Any]]:
    """Parse results.jsonl rows (side A|B, key, metric, unit, value); raise SampleError."""
    samples: list[dict[str, Any]] = []
    for number, line in enumerate(stream, 1):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError as exc:
            raise SampleError(f"line {number}: invalid JSON: {exc}") from None
        if not isinstance(row, dict):
            raise SampleError(f"line {number}: expected a JSON object")
        for field in ("side", "key", "metric", "unit", "value"):
            if field not in row:
                raise SampleError(f"line {number}: missing field {field!r}")
        if row["side"] not in ("A", "B"):
            raise SampleError(f"line {number}: side must be A or B, got {row['side']!r}")
        row["value"] = validate_samples([row["value"]])[0]
        samples.append(row)
    if not samples:
        raise SampleError("no samples")
    return samples


def ab_compare(samples: Iterable[dict[str, Any]]) -> tuple[list[dict[str, Any]], int]:
    """Per (key, metric, unit) B-vs-A rows sorted by |delta|, plus the number of
    groups skipped because one side has no samples.

    ``delta_pct`` is the raw change of B's median against A's. The verdict is
    direction-aware (``metric_direction``): ``noise`` when |delta| is below
    max(1%, 2x the larger MAD/median spread), else ``better`` or ``worse``.
    """
    groups: dict[tuple[str, str, str], dict[str, list[float]]] = {}
    for s in samples:
        sides = groups.setdefault((s["key"], s["metric"], s["unit"]), {"A": [], "B": []})
        sides[s["side"]].append(s["value"])
    rows: list[dict[str, Any]] = []
    skipped = 0
    for (key, metric, unit), sides in groups.items():
        if not sides["A"] or not sides["B"]:
            skipped += 1
            continue
        med_a = summarize(sides["A"])["median"]
        med_b = summarize(sides["B"])["median"]
        spread_a = _spread(sides["A"], med_a)
        spread_b = _spread(sides["B"], med_b)
        direction = metric_direction(metric, unit)
        threshold = max(AB_FLOOR_PCT, AB_SPREAD_FACTOR * max(spread_a, spread_b) * 100.0)
        delta = (med_b - med_a) / abs(med_a) * 100.0 if med_a else None
        if delta is None or abs(delta) < threshold:
            verdict = "noise"
        else:
            verdict = "better" if (delta > 0) == (direction == "higher") else "worse"
        rows.append(
            {
                "key": key,
                "metric": metric,
                "unit": unit,
                "direction": direction,
                "a_median": med_a,
                "b_median": med_b,
                "a_n": len(sides["A"]),
                "b_n": len(sides["B"]),
                "a_spread": spread_a,
                "b_spread": spread_b,
                "delta_pct": delta,
                "threshold_pct": threshold,
                "verdict": verdict,
            }
        )
    rows.sort(key=lambda r: -abs(r["delta_pct"]) if r["delta_pct"] is not None else 0.0)
    return rows, skipped


def ab_table(rows: Sequence[dict[str, Any]]) -> str:
    """Aligned text table, one line per row (input order)."""
    header = ["key", "metric", "A", "B", "delta%", "spread A/B %", "n A/B", "verdict"]
    body = [
        [
            r["key"],
            r["metric"],
            format(r["a_median"], ".4g"),
            format(r["b_median"], ".4g"),
            "n/a" if r["delta_pct"] is None else format(r["delta_pct"], "+.2f"),
            f"{r['a_spread'] * 100:.1f}/{r['b_spread'] * 100:.1f}",
            f"{r['a_n']}/{r['b_n']}",
            r["verdict"],
        ]
        for r in rows
    ]
    table = [header, *body]
    widths = [max(len(row[i]) for row in table) for i in range(len(header))]
    lines = (" ".join(cell.ljust(widths[i]) for i, cell in enumerate(row)) for row in table)
    return "\n".join(line.rstrip() for line in lines)


def _cmd_ab(path: str) -> None:
    try:
        with open(path, encoding="utf-8") as f:
            samples = ab_load(f)
    except (OSError, SampleError) as exc:
        print(f"invalid input: {exc}", file=sys.stderr)
        raise SystemExit(1) from None
    rows, skipped = ab_compare(samples)
    counts = {v: sum(1 for r in rows if r["verdict"] == v) for v in ("better", "worse", "noise")}
    counts["skipped"] = skipped
    out = Path(path).with_name("ab.json")
    artifact = {"schema": SCHEMA, "counts": counts, "rows": rows}
    out.write_text(to_json(artifact) + "\n", encoding="utf-8")
    print(ab_table(rows))
    print(
        "\nB vs A: "
        + "  ".join(f"{name} {n}" for name, n in counts.items())
        + f"  (noise: |delta| < max({AB_FLOOR_PCT:g}%, {AB_SPREAD_FACTOR:g}x spread))"
    )


# --- README report ---

README_START = "<!-- benchmarks:start -->"
README_END = "<!-- benchmarks:end -->"

_LLAMA_TASKS = {
    "vision": "describe an image",
    "ocr": "read a newspaper page",
    "tts": "speak one sentence",
    "asr": "transcribe a clip",
    "embed": "embed three sentences",
    "rerank": "rank three documents",
}

_AUDIOCPP_TASKS = {
    "asr": "transcribe four_speaker_short.wav (28 s)",
    "diar": "diarize four_speaker_short.wav (28 s)",
    "tts": "speak one sentence",
    "gen": "30 s song",
}


def _medians(artifact: dict[str, Any]) -> dict[tuple[str, str], tuple[float, str]]:
    return {
        (s["model"], s["metric"]): (s["median"], s["unit"])
        for s in artifact["series"]
        if s["valid"]
    }


def _cells(
    entry: dict[str, Any], tool: str, med: dict[tuple[str, str], tuple[float, str]]
) -> list[str]:
    """Cells after Model and File for one manifest entry; a value without samples is "failed"."""
    name = entry["name"]

    def get(metric: str, spec: str, unit: str = "") -> str:
        hit = med.get((name, metric))
        return "failed" if hit is None else f"{hit[0]:{spec}}{unit}"

    if tool == "llama-cpp" and entry.get("mode") not in _LLAMA_TASKS:
        mtp = entry.get("mode") == "mtp"
        chat = [get(m, ".0f") if mtp else "—" for m in ("chat t/s", "chat mtp t/s")]
        return [get("pp512 t/s", ".0f"), get("tg128 t/s", ".1f"), *chat]
    if tool == "llama-cpp":
        return [_LLAMA_TASKS[entry["mode"]], get("s/run", ".1f", " s")]
    if tool == "stable-diffusion-cpp":
        args = f" {entry.get('args', '')} "
        kind = "video" if " vid_gen " in args else "image edit" if " -r " in args else "image"
        workload = f"{entry['width']}x{entry['height']} {kind}, {entry['steps']} steps"
        return [workload, get("s/image", ".1f", " s")]
    if tool == "audio-cpp":
        workload = _AUDIOCPP_TASKS[entry["task"]]
        args = entry.get("args", "").split()
        if "--num-inference-steps" in args:
            workload += f", {args[args.index('--num-inference-steps') + 1]} steps"
        return [workload, get("s/run", ".2f", " s")]
    raise ValueError(f"no README layout for tool {tool}")


def _model_file(entry: dict[str, Any]) -> str:
    raw = entry.get("file") or entry.get("file_tpl", "")
    return raw.replace("{quant}", "Q8_0").rsplit("/", 1)[-1]


# llama-cpp text models get one column per number; every other entry is a workload and a time
_GEN_COLUMNS = ("pp512 t/s", "tg128 t/s", "Chat t/s", "Chat + MTP t/s")
_TASK_COLUMNS = ("Workload", "Time")


def _measured(artifact: dict[str, Any], fork: str, day: str) -> str:
    meta = artifact["metadata"]
    runs, warmups = meta.get("runs", 1), meta.get("warmups", 0)
    samples = "1 run" if runs == 1 else f"median of {runs} runs"
    if warmups:
        samples += f" after {warmups} warm-up" + ("s" if warmups > 1 else "")
    return f"Fork `{fork[:12]}`, {day}, {samples}."


def _table(columns: Sequence[str], rows: Sequence[Sequence[str]]) -> list[str]:
    # numbers and times are right-aligned so their digits line up
    align = [" --- " if c == "Workload" else " ---: " for c in columns]
    return [
        "| " + " | ".join(("Model", "File", *columns)) + " |",
        "| --- | --- |" + "|".join(align) + "|",
        *("| " + " | ".join(row) + " |" for row in rows),
    ]


def kept_sections(block: str) -> dict[str, list[str]]:
    """Each tool's section of an existing README block, heading first; an older layout has none."""
    sections: dict[str, list[str]] = {}
    tool = None
    for line in block.splitlines():
        if line.startswith("### "):
            tool = line[4:].strip()
            sections[tool] = []
        if tool is not None and line != README_END:
            sections[tool].append(line)
    for lines in sections.values():
        while lines and not lines[-1].strip():
            lines.pop()
    return sections


def _section(
    tool: str, entries: Sequence[dict[str, Any]], artifact: dict[str, Any], fork: str, day: str
) -> list[str]:
    med = _medians(artifact)
    gen = [e for e in entries if tool == "llama-cpp" and e.get("mode") not in _LLAMA_TASKS]
    rest = [e for e in entries if e not in gen]
    lines = [f"### {tool}", "", _measured(artifact, fork, day)]
    for group, columns in ((gen, _GEN_COLUMNS), (rest, _TASK_COLUMNS)):
        if not group:
            continue
        rows = [[e["name"], f"`{_model_file(e)}`", *_cells(e, tool, med)] for e in group]
        lines += ["", *_table(columns, rows)]
        tokens = sorted({str(e.get("n_predict", 256)) for e in group if e.get("mode") == "mtp"})
        if tokens:
            lines += [
                "",
                f"Chat: a {' / '.join(tokens)}-token answer through `llama-server`, without and"
                " with MTP drafting.",
            ]
    return lines


def readme_table(
    artifacts: Sequence[dict[str, Any]],
    manifest: dict[str, Any],
    header: str,
    fork: str = "unknown",
    day: str = "",
    kept: dict[str, list[str]] | None = None,
) -> str:
    """README block, markers included: a section per tool in manifest order, with the full-tier
    models of each artifact's tool, or the kept section of a tool without an artifact."""
    fresh = {a["metadata"]["tool"]: a for a in artifacts}
    unknown = [tool for tool in fresh if tool not in manifest["tools"]]
    if unknown:
        raise ValueError(f"no manifest entry for tool {unknown[0]}")
    lines = [README_START, "", header]
    for tool in manifest["tools"]:
        artifact = fresh.get(tool)
        if artifact is not None:
            entries = manifest["tools"][tool]["models"]["full"]
            lines += ["", *_section(tool, entries, artifact, fork, day)]
        elif kept and tool in kept:
            lines += ["", *kept[tool]]
    lines += ["", README_END]
    return "\n".join(lines)


def readme_update(text: str, block: str) -> str:
    """Replace the README's marker-delimited block; both markers must be present once."""
    if text.count(README_START) != 1 or text.count(README_END) != 1:
        raise ValueError(f"README needs exactly one {README_START} and one {README_END}")
    head, rest = text.split(README_START)
    _, tail = rest.split(README_END)
    return head + block + tail


def _cmd_readme(rest: list[str]) -> None:
    opts: dict[str, str] = {}
    paths: list[str] = []
    while rest:
        arg = rest.pop(0)
        if arg in ("--manifest", "--readme", "--header", "--fork", "--date"):
            if not rest:
                _usage_error(f"{arg} requires a value")
            opts[arg] = rest.pop(0)
        else:
            paths.append(arg)
    if "--manifest" not in opts or "--readme" not in opts or not paths:
        _usage_error(
            "readme needs --manifest FILE --readme FILE [--header TEXT] [--fork SHA] [--date DAY]"
            " ARTIFACT.json ..."
        )
    manifest = json.loads(Path(opts["--manifest"]).read_text(encoding="utf-8"))
    artifacts = [json.loads(Path(p).read_text(encoding="utf-8")) for p in paths]
    readme = Path(opts["--readme"])
    try:
        text = readme.read_text(encoding="utf-8")
        old = (
            text.split(README_START, 1)[-1].split(README_END, 1)[0] if README_START in text else ""
        )
        block = readme_table(
            artifacts,
            manifest,
            opts.get("--header", ""),
            opts.get("--fork", "unknown"),
            opts.get("--date", datetime.now(timezone.utc).date().isoformat()),
            kept_sections(old),
        )
        readme.write_text(readme_update(text, block), encoding="utf-8")
    except (KeyError, ValueError) as exc:
        print(f"readme: {exc}", file=sys.stderr)
        raise SystemExit(1) from None
    print(block)


# --- CLI ---


def _read_observations(stream: TextIO, meta: dict[str, Any]) -> list[dict[str, Any]]:
    """Parse tab-separated sample rows: mode, model, metric, unit, value."""
    observations: list[dict[str, Any]] = []
    counters: dict[tuple[str, str, str, str], int] = {}
    for line in stream:
        line = line.rstrip("\n")
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) != 5:
            raise SampleError(f"expected 5 tab-separated fields, got {len(parts)}: {line!r}")
        mode, model, metric, unit, value = parts
        key = (model, metric, mode, unit or "s")
        sample_index = counters.get(key, 0)
        counters[key] = sample_index + 1
        observations.append(
            make_observation(
                tool=meta.get("tool", ""),
                model=model,
                mode=mode,
                metric=metric,
                value=value,
                unit=unit or "s",
                sample_index=sample_index,
                host=meta.get("host"),
                ref=meta.get("ref"),
                arch=meta.get("arch"),
                run_date=meta.get("date"),
                workload=meta.get("workload"),
            )
        )
    return observations


def _usage_error(message: str) -> None:
    print(f"benchmark.py: {message}", file=sys.stderr)
    print(
        "usage: benchmark.py now | stats [VALUE ...] | aggregate [--meta JSON] | ab RESULTS.jsonl"
        " | readme --manifest FILE --readme FILE [--header TEXT] ARTIFACT.json ...",
        file=sys.stderr,
    )
    raise SystemExit(2)


def main(argv: list[str] | None = None, stdin: TextIO | None = None) -> None:
    """CLI entry point; accepts argv/stdin explicitly so tests need no patching."""
    args = list(sys.argv[1:] if argv is None else argv)
    stream: TextIO = sys.stdin if stdin is None else stdin
    if not args:
        _usage_error("missing command")
    cmd = args[0]
    rest = args[1:]
    if cmd == "now":
        print(f"{monotonic():.9f}")
        return
    if cmd == "stats":
        try:
            values = validate_samples(rest)
        except SampleError as exc:
            print(f"invalid samples: {exc}", file=sys.stderr)
            raise SystemExit(1) from None
        print(to_json(summarize(values)))
        return
    if cmd == "aggregate":
        meta: dict[str, Any] = {}
        if rest:
            if rest[0] != "--meta" or len(rest) != 2:
                _usage_error("aggregate accepts only --meta JSON")
            try:
                meta = json.loads(rest[1])
            except json.JSONDecodeError as exc:
                _usage_error(f"invalid --meta JSON: {exc}")
            if not isinstance(meta, dict):
                _usage_error("--meta must be a JSON object")
        try:
            observations = _read_observations(stream, meta)
        except SampleError as exc:
            print(f"invalid samples: {exc}", file=sys.stderr)
            raise SystemExit(1) from None
        artifact = serialize_result(meta, observations)
        print(to_json(artifact))
        if not artifact["valid"]:
            print("no valid sample series", file=sys.stderr)
            raise SystemExit(1)
        return
    if cmd == "ab":
        if len(rest) != 1:
            _usage_error("ab takes exactly one RESULTS.jsonl path")
        _cmd_ab(rest[0])
        return
    if cmd == "readme":
        _cmd_readme(rest)
        return
    _usage_error(f"unknown command: {cmd}")


if __name__ == "__main__":
    main()
