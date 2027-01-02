"""Unit tests for scripts/benchmark.py (timing, statistics, serialization)."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import math
import tempfile
import unittest
from datetime import date
from pathlib import Path

_BENCH_FILE = Path(__file__).resolve().parent.parent / "benchmark.py"
_SPEC = importlib.util.spec_from_file_location("benchmark", _BENCH_FILE)
if _SPEC is None or _SPEC.loader is None:
    raise ImportError(f"cannot load benchmark module from {_BENCH_FILE}")
loader = _SPEC.loader
benchmark = importlib.util.module_from_spec(_SPEC)
loader.exec_module(benchmark)


class _FakeClock:
    """Controllable clock for deterministic Timer tests."""

    def __init__(self) -> None:
        self.now = 0.0

    def __call__(self) -> float:
        return self.now


class TimingTests(unittest.TestCase):
    def test_monotonic_never_decreases(self) -> None:
        first = benchmark.monotonic()
        second = benchmark.monotonic()
        self.assertGreaterEqual(second, first)

    def test_elapsed_seconds(self) -> None:
        self.assertEqual(benchmark.elapsed(1.0, 2.5), 1.5)

    def test_elapsed_rejects_backwards_clock(self) -> None:
        with self.assertRaises(ValueError):
            benchmark.elapsed(3.0, 1.0)

    def test_timer_times_callable(self) -> None:
        clock = _FakeClock()
        timer = benchmark.Timer(clock=clock)

        def work() -> None:
            clock.now = 4.0

        self.assertEqual(timer.time(work), 4.0)

    def test_timer_context_and_elapsed(self) -> None:
        clock = _FakeClock()
        with benchmark.Timer(clock=clock) as timer:
            clock.now = 2.0
        self.assertEqual(timer.elapsed, 2.0)

    def test_timer_stop_is_one_shot(self) -> None:
        clock = _FakeClock()
        timer = benchmark.Timer(clock=clock)
        timer.start()
        clock.now = 3.0
        self.assertEqual(timer.stop(), 3.0)
        with self.assertRaises(RuntimeError):
            timer.stop()

    def test_timer_elapsed_before_start_raises(self) -> None:
        with self.assertRaises(RuntimeError):
            _ = benchmark.Timer().elapsed

    def test_collect_monotonic_samples(self) -> None:
        samples = [benchmark.Timer().time(lambda: None) for _ in range(5)]
        self.assertEqual(len(samples), 5)
        self.assertTrue(all(math.isfinite(value) for value in samples))
        self.assertTrue(all(value >= 0.0 for value in samples))


class SampleValidationTests(unittest.TestCase):
    def test_empty_raises(self) -> None:
        with self.assertRaises(benchmark.SampleError):
            benchmark.validate_samples([])

    def test_non_numeric_raises(self) -> None:
        for bad in ("abc", None, object()):
            with self.assertRaises(benchmark.SampleError):
                benchmark.validate_samples([1.0, bad])

    def test_bool_rejected(self) -> None:
        with self.assertRaises(benchmark.SampleError):
            benchmark.validate_samples([True])

    def test_non_finite_rejected(self) -> None:
        for bad in (float("nan"), float("inf"), float("-inf"), "nan"):
            with self.assertRaises(benchmark.SampleError):
                benchmark.validate_samples([1.0, bad])

    def test_numeric_strings_accepted(self) -> None:
        self.assertEqual(benchmark.validate_samples(["1", "2.5", "3e1"]), [1.0, 2.5, 30.0])

    def test_returns_fresh_float_list(self) -> None:
        source = [1, 2, 3]
        result = benchmark.validate_samples(source)
        self.assertEqual(result, [1.0, 2.0, 3.0])
        self.assertIsNot(result, source)


class PercentileTests(unittest.TestCase):
    def test_single_sample(self) -> None:
        self.assertEqual(benchmark.percentile([5.0], 95.0), 5.0)

    def test_p95_odd_count(self) -> None:
        self.assertAlmostEqual(benchmark.percentile([1.0, 2.0, 3.0, 4.0, 5.0], 95.0), 4.8)

    def test_p95_even_count(self) -> None:
        values = [float(n) for n in range(1, 11)]
        self.assertAlmostEqual(benchmark.percentile(values, 95.0), 9.55)

    def test_median_odd_count(self) -> None:
        self.assertEqual(benchmark.percentile([1.0, 2.0, 3.0, 4.0, 5.0], 50.0), 3.0)

    def test_median_even_count(self) -> None:
        self.assertEqual(benchmark.percentile([1.0, 2.0, 3.0, 4.0], 50.0), 2.5)

    def test_p0_and_p100(self) -> None:
        values = [3.0, 1.0, 2.0, 5.0, 4.0]
        ordered = sorted(values)
        self.assertEqual(benchmark.percentile(ordered, 0.0), 1.0)
        self.assertEqual(benchmark.percentile(ordered, 100.0), 5.0)

    def test_repeated_values(self) -> None:
        self.assertEqual(benchmark.percentile([2.0, 2.0, 2.0], 95.0), 2.0)

    def test_empty_raises(self) -> None:
        with self.assertRaises(benchmark.SampleError):
            benchmark.percentile([], 95.0)

    def test_out_of_range_raises(self) -> None:
        for p in (-1.0, 101.0):
            with self.assertRaises(ValueError):
                benchmark.percentile([1.0, 2.0], p)


class SummaryTests(unittest.TestCase):
    def test_valid_summary_fields(self) -> None:
        summary = benchmark.summarize([1, 2, 3, 4, 5])
        self.assertTrue(summary["valid"])
        self.assertEqual(summary["count"], 5)
        self.assertEqual(summary["min"], 1.0)
        self.assertEqual(summary["max"], 5.0)
        self.assertEqual(summary["median"], 3.0)
        self.assertAlmostEqual(summary["p95"], 4.8)

    def test_one_sample_summary(self) -> None:
        summary = benchmark.summarize([7.5])
        self.assertEqual(summary["median"], 7.5)
        self.assertEqual(summary["p95"], 7.5)
        self.assertEqual(summary["min"], 7.5)
        self.assertEqual(summary["max"], 7.5)

    def test_odd_and_even_medians(self) -> None:
        self.assertEqual(benchmark.summarize([1, 2, 3, 4, 5])["median"], 3.0)
        self.assertEqual(benchmark.summarize([1, 2, 3, 4])["median"], 2.5)

    def test_empty_summary_invalid(self) -> None:
        summary = benchmark.summarize([])
        self.assertFalse(summary["valid"])
        self.assertEqual(summary["count"], 0)
        self.assertIsNone(summary["median"])
        self.assertIsNone(summary["p95"])

    def test_mixed_samples_summary_invalid(self) -> None:
        summary = benchmark.summarize(["1", "x", 3.0])
        self.assertFalse(summary["valid"])
        self.assertEqual(summary["count"], 2)

    def test_non_finite_summary_invalid(self) -> None:
        summary = benchmark.summarize([1.0, float("nan")])
        self.assertFalse(summary["valid"])
        self.assertEqual(summary["count"], 1)


class ObservationTests(unittest.TestCase):
    def test_minimal_observation_keys(self) -> None:
        obs = benchmark.make_observation(
            tool="llama-cpp", model="Qwen3-0.6B", mode="cold", metric="pp512 t/s", value=12.3
        )
        self.assertEqual(obs["tool"], "llama-cpp")
        self.assertEqual(obs["model"], "Qwen3-0.6B")
        self.assertEqual(obs["mode"], "cold")
        self.assertEqual(obs["metric"], "pp512 t/s")
        self.assertEqual(obs["value"], 12.3)
        self.assertEqual(obs["unit"], "s")
        self.assertEqual(obs["sample_index"], 0)
        for key in ("host", "ref", "arch", "workload"):
            self.assertNotIn(key, obs)

    def test_cold_and_warm_modes_accepted(self) -> None:
        benchmark.make_observation(tool="t", model="m", mode="cold", metric="x", value=1.0)
        benchmark.make_observation(tool="t", model="m", mode="warm", metric="x", value=1.0)

    def test_invalid_mode_raises(self) -> None:
        with self.assertRaises(ValueError):
            benchmark.make_observation(tool="t", model="m", mode="hot", metric="x", value=1.0)

    def test_metadata_included_when_supplied(self) -> None:
        obs = benchmark.make_observation(
            tool="t",
            model="m",
            mode="cold",
            metric="x",
            value=1.0,
            host="M2 Max",
            ref="abc123",
            arch="arm64",
            workload={"runs": 3, "warmups": 1},
        )
        self.assertEqual(obs["host"], "M2 Max")
        self.assertEqual(obs["ref"], "abc123")
        self.assertEqual(obs["arch"], "arm64")
        self.assertEqual(obs["workload"], {"runs": 3, "warmups": 1})

    def test_value_coerced_from_numeric_string(self) -> None:
        obs = benchmark.make_observation(tool="t", model="m", mode="cold", metric="x", value="2.5")
        self.assertEqual(obs["value"], 2.5)

    def test_non_numeric_value_raises(self) -> None:
        with self.assertRaises(benchmark.SampleError):
            benchmark.make_observation(tool="t", model="m", mode="cold", metric="x", value="n/a")

    def test_default_date(self) -> None:
        obs = benchmark.make_observation(tool="t", model="m", mode="cold", metric="x", value=1.0)
        self.assertEqual(obs["date"], date.today().isoformat())

    def test_supplied_date_used(self) -> None:
        obs = benchmark.make_observation(
            tool="t", model="m", mode="cold", metric="x", value=1.0, run_date="2026-08-09"
        )
        self.assertEqual(obs["date"], "2026-08-09")


class SerializationTests(unittest.TestCase):
    def _obs(self, mode: str, value: float, metric: str = "pp512 t/s") -> dict:
        return benchmark.make_observation(
            tool="llama-cpp", model="m", mode=mode, metric=metric, value=value
        )

    def test_to_json_deterministic(self) -> None:
        payload = {"b": [1, 2], "a": {"z": 1, "y": None}}
        self.assertEqual(benchmark.to_json(payload), benchmark.to_json(payload))
        self.assertNotIn(" ", benchmark.to_json(payload))

    def test_json_round_trip(self) -> None:
        payload = {"a": [1.5, None, "x"], "b": {"c": True}}
        self.assertEqual(json.loads(benchmark.to_json(payload)), payload)

    def test_to_jsonl_lines(self) -> None:
        obs = [self._obs("cold", 1.0), self._obs("warm", 2.0)]
        lines = benchmark.to_jsonl(obs)
        self.assertTrue(lines.endswith("\n"))
        parsed = [json.loads(line) for line in lines.splitlines()]
        self.assertEqual(len(parsed), 2)
        self.assertEqual([o["value"] for o in parsed], [1.0, 2.0])

    def test_serialize_result_shape(self) -> None:
        observations = [self._obs("cold", 1.0), self._obs("cold", 3.0)]
        artifact = benchmark.serialize_result({"tool": "llama-cpp"}, observations)
        self.assertEqual(artifact["schema"], benchmark.SCHEMA)
        self.assertEqual(artifact["metadata"], {"tool": "llama-cpp"})
        self.assertEqual(len(artifact["observations"]), 2)
        self.assertTrue(artifact["valid"])

    def test_series_grouped_by_mode(self) -> None:
        observations = [self._obs("cold", 1.0), self._obs("cold", 3.0), self._obs("warm", 2.0)]
        artifact = benchmark.serialize_result({}, observations)
        self.assertEqual(len(artifact["series"]), 2)
        cold = next(s for s in artifact["series"] if s["mode"] == "cold")
        warm = next(s for s in artifact["series"] if s["mode"] == "warm")
        self.assertEqual(cold["count"], 2)
        self.assertEqual(cold["median"], 2.0)
        self.assertEqual(warm["count"], 1)
        self.assertEqual(warm["median"], 2.0)

    def test_artifact_invalid_when_series_invalid(self) -> None:
        observations = [self._obs("cold", 1.0), self._obs("cold", float("inf"))]
        artifact = benchmark.serialize_result({}, observations)
        self.assertFalse(artifact["valid"])
        self.assertFalse(artifact["series"][0]["valid"])


class DirectionTests(unittest.TestCase):
    """Metric improvement direction recorded on artifact series (schema v2)."""

    def test_throughput_higher(self) -> None:
        self.assertEqual(benchmark.metric_direction("pp512 t/s", "t/s"), "higher")
        self.assertEqual(benchmark.metric_direction("tg128 t/s", "t/s"), "higher")

    def test_flops_and_bandwidth_higher(self) -> None:
        self.assertEqual(benchmark.metric_direction("GFLOPS", "GFLOPS"), "higher")
        self.assertEqual(benchmark.metric_direction("GB/s", "GB/s"), "higher")
        self.assertEqual(benchmark.metric_direction("us/run", "us"), "lower")

    def test_realtime_higher(self) -> None:
        self.assertEqual(benchmark.metric_direction("realtime", "x"), "higher")

    def test_latencies_lower(self) -> None:
        self.assertEqual(benchmark.metric_direction("encode ms", "ms"), "lower")
        self.assertEqual(benchmark.metric_direction("s/image", "s"), "lower")
        self.assertEqual(benchmark.metric_direction("wall", "s"), "lower")
        self.assertEqual(benchmark.metric_direction("rtf", "x"), "lower")

    def test_schema_is_v2(self) -> None:
        self.assertEqual(benchmark.SCHEMA, "ggml-metal-dist/benchmark/v2")

    def test_series_carries_direction(self) -> None:
        observations = [
            benchmark.make_observation(
                tool="t", model="m", mode="cold", metric="pp512 t/s", value=1.0, unit="t/s"
            )
        ]
        artifact = benchmark.serialize_result({}, observations)
        self.assertEqual(artifact["schema"], "ggml-metal-dist/benchmark/v2")
        self.assertEqual(artifact["series"][0]["direction"], "higher")
        self.assertEqual(artifact["series"][0]["unit"], "t/s")

    def test_series_direction_lower_for_wall_time(self) -> None:
        observations = [
            benchmark.make_observation(
                tool="t", model="m", mode="cold", metric="s/e2e", value=2.5, unit="s"
            )
        ]
        artifact = benchmark.serialize_result({}, observations)
        self.assertEqual(artifact["series"][0]["direction"], "lower")


class CliTests(unittest.TestCase):
    def _run(self, argv: list[str], stdin: str = "") -> tuple[str, int]:
        out = io.StringIO()
        err = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                benchmark.main(argv, stdin=io.StringIO(stdin))
            except SystemExit as exc:
                return out.getvalue(), 0 if exc.code is None else int(exc.code)
        return out.getvalue(), 0

    def test_now_prints_float(self) -> None:
        out, code = self._run(["now"])
        self.assertEqual(code, 0)
        self.assertRegex(out.strip(), r"^\d+\.\d{9}$")

    def test_stats_json(self) -> None:
        out, code = self._run(["stats", "1", "2", "3"])
        self.assertEqual(code, 0)
        summary = json.loads(out)
        self.assertEqual(summary["median"], 2.0)
        self.assertEqual(summary["count"], 3)
        self.assertTrue(summary["valid"])

    def test_stats_empty_exits_nonzero(self) -> None:
        _, code = self._run(["stats"])
        self.assertEqual(code, 1)

    def test_stats_non_finite_exits_nonzero(self) -> None:
        _, code = self._run(["stats", "1", "nan"])
        self.assertEqual(code, 1)

    def test_aggregate_valid(self) -> None:
        rows = "cold\tm\tpp512 t/s\tt/s\t12.5\ncold\tm\tpp512 t/s\tt/s\t13.0\n"
        out, code = self._run(["aggregate"], stdin=rows)
        self.assertEqual(code, 0)
        artifact = json.loads(out)
        self.assertTrue(artifact["valid"])
        self.assertEqual(len(artifact["observations"]), 2)
        self.assertEqual([o["sample_index"] for o in artifact["observations"]], [0, 1])
        self.assertAlmostEqual(artifact["series"][0]["median"], 12.75)

    def test_aggregate_merges_meta(self) -> None:
        meta = json.dumps({"tool": "llama-cpp", "ref": "abc123", "host": "M2 Max"})
        rows = "cold\tm\tpp512 t/s\tt/s\t1.0\n"
        out, code = self._run(["aggregate", "--meta", meta], stdin=rows)
        self.assertEqual(code, 0)
        artifact = json.loads(out)
        self.assertEqual(artifact["metadata"]["tool"], "llama-cpp")
        self.assertEqual(artifact["observations"][0]["tool"], "llama-cpp")
        self.assertEqual(artifact["observations"][0]["ref"], "abc123")
        self.assertEqual(artifact["observations"][0]["host"], "M2 Max")

    def test_aggregate_empty_exits_nonzero(self) -> None:
        _, code = self._run(["aggregate"])
        self.assertEqual(code, 1)

    def test_aggregate_malformed_row_exits_nonzero(self) -> None:
        _, code = self._run(["aggregate"], stdin="cold\tm\tonly-three-fields\n")
        self.assertEqual(code, 1)

    def test_unknown_command_exits_two(self) -> None:
        _, code = self._run(["frobnicate"])
        self.assertEqual(code, 2)


def _ab_rows(key: str, metric: str, unit: str, a: list[float], b: list[float]) -> list[dict]:
    rows = []
    for side, values in (("A", a), ("B", b)):
        for value in values:
            rows.append({"side": side, "key": key, "metric": metric, "unit": unit, "value": value})
    return rows


class AbCompareTests(unittest.TestCase):
    def _verdict(self, metric: str, unit: str, a: list[float], b: list[float]) -> dict:
        rows, skipped = benchmark.ab_compare(_ab_rows("k", metric, unit, a, b))
        self.assertEqual(skipped, 0)
        self.assertEqual(len(rows), 1)
        return rows[0]

    def test_higher_is_better_improvement(self) -> None:
        row = self._verdict("pp512 t/s", "t/s", [100.0] * 3, [110.0] * 3)
        self.assertEqual(row["verdict"], "better")
        self.assertAlmostEqual(row["delta_pct"], 10.0)

    def test_higher_is_better_regression(self) -> None:
        row = self._verdict("pp512 t/s", "t/s", [100.0] * 3, [90.0] * 3)
        self.assertEqual(row["verdict"], "worse")
        self.assertAlmostEqual(row["delta_pct"], -10.0)

    def test_lower_is_better_drop_is_better(self) -> None:
        row = self._verdict("us/run", "us", [100.0] * 3, [80.0] * 3)
        self.assertEqual(row["verdict"], "better")
        self.assertAlmostEqual(row["delta_pct"], -20.0)

    def test_lower_is_better_rise_is_worse(self) -> None:
        row = self._verdict("us/run", "us", [100.0] * 3, [125.0] * 3)
        self.assertEqual(row["verdict"], "worse")

    def test_gflops_is_higher_better(self) -> None:
        row = self._verdict("GFLOPS", "GFLOPS", [200.0] * 2, [220.0] * 2)
        self.assertEqual(row["verdict"], "better")

    def test_small_delta_is_noise(self) -> None:
        row = self._verdict("us/run", "us", [100.0] * 3, [100.5] * 3)
        self.assertEqual(row["verdict"], "noise")

    def test_delta_inside_twice_spread_is_noise(self) -> None:
        # A median 100, deviations [20, 10, 0, 10, 20] -> MAD 10 -> spread 10% -> threshold 20%.
        a = [80.0, 90.0, 100.0, 110.0, 120.0]
        self.assertEqual(self._verdict("us/run", "us", a, [115.0] * 5)["verdict"], "noise")
        self.assertEqual(self._verdict("us/run", "us", a, [130.0] * 5)["verdict"], "worse")

    def test_spread_is_reported_as_mad_over_median(self) -> None:
        row = self._verdict("us/run", "us", [80.0, 90.0, 100.0, 110.0, 120.0], [100.0] * 5)
        self.assertAlmostEqual(row["a_spread"], 0.10)
        self.assertEqual(row["b_spread"], 0.0)

    def test_rows_sorted_by_absolute_delta(self) -> None:
        samples = (
            _ab_rows("small", "us/run", "us", [100.0], [101.5])
            + _ab_rows("big", "us/run", "us", [100.0], [150.0])
            + _ab_rows("mid", "us/run", "us", [100.0], [90.0])
        )
        rows, _ = benchmark.ab_compare(samples)
        self.assertEqual([r["key"] for r in rows], ["big", "mid", "small"])

    def test_one_sided_group_is_skipped(self) -> None:
        samples = _ab_rows("both", "us/run", "us", [1.0], [1.0])
        samples += _ab_rows("only-a", "us/run", "us", [1.0], [])
        rows, skipped = benchmark.ab_compare(samples)
        self.assertEqual([r["key"] for r in rows], ["both"])
        self.assertEqual(skipped, 1)

    def test_zero_baseline_has_no_delta(self) -> None:
        row = self._verdict("us/run", "us", [0.0], [5.0])
        self.assertIsNone(row["delta_pct"])
        self.assertEqual(row["verdict"], "noise")


class AbCliTests(unittest.TestCase):
    def _ab(self, text: str | None) -> tuple[str, int, Path]:
        tmp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(tmp_dir.cleanup)
        tmp = Path(tmp_dir.name)
        path = tmp / "results.jsonl"
        if text is not None:
            path.write_text(text, encoding="utf-8")
        out = io.StringIO()
        err = io.StringIO()
        code = 0
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                benchmark.main(["ab", str(path)])
            except SystemExit as exc:
                code = 0 if exc.code is None else int(exc.code)
        return out.getvalue(), code, tmp

    def _jsonl(self, rows: list[dict]) -> str:
        return "".join(json.dumps(r) + "\n" for r in rows)

    def test_prints_table_and_writes_ab_json(self) -> None:
        rows = _ab_rows("MUL_MAT(case)", "us/run", "us", [100.0] * 2, [80.0] * 2)
        out, code, tmp = self._ab(self._jsonl(rows))
        self.assertEqual(code, 0)
        self.assertIn("MUL_MAT(case)", out)
        self.assertIn("better", out)
        artifact = json.loads((tmp / "ab.json").read_text(encoding="utf-8"))
        self.assertEqual(artifact["counts"], {"better": 1, "worse": 0, "noise": 0, "skipped": 0})
        self.assertEqual(artifact["rows"][0]["verdict"], "better")

    def test_worse_still_exits_zero(self) -> None:
        rows = _ab_rows("k", "us/run", "us", [100.0], [200.0])
        _, code, _ = self._ab(self._jsonl(rows))
        self.assertEqual(code, 0)

    def test_empty_file_is_invalid(self) -> None:
        _, code, _ = self._ab("")
        self.assertEqual(code, 1)

    def test_missing_file_is_invalid(self) -> None:
        _, code, _ = self._ab(None)
        self.assertEqual(code, 1)

    def test_bad_json_line_is_invalid(self) -> None:
        _, code, _ = self._ab("{not json\n")
        self.assertEqual(code, 1)

    def test_missing_field_is_invalid(self) -> None:
        _, code, _ = self._ab('{"side": "A", "key": "k", "metric": "m", "value": 1}\n')
        self.assertEqual(code, 1)

    def test_unknown_side_is_invalid(self) -> None:
        rows = [{"side": "C", "key": "k", "metric": "m", "unit": "us", "value": 1.0}]
        _, code, _ = self._ab(self._jsonl(rows))
        self.assertEqual(code, 1)

    def test_non_numeric_value_is_invalid(self) -> None:
        rows = [{"side": "A", "key": "k", "metric": "m", "unit": "us", "value": "fast"}]
        _, code, _ = self._ab(self._jsonl(rows))
        self.assertEqual(code, 1)

    def test_missing_path_argument_is_usage_error(self) -> None:
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
            benchmark.main(["ab"])
        self.assertEqual(ctx.exception.code, 2)


def _artifact(
    tool: str, rows: list[tuple[str, str, float]], runs: int = 3, warmups: int = 0
) -> dict:
    series = [
        {"model": m, "metric": metric, "mode": "cold", "unit": "s", "median": v, "valid": True}
        for m, metric, v in rows
    ]
    return {"metadata": {"tool": tool, "runs": runs, "warmups": warmups}, "series": series}


_FORK = "0123456789abcdef"
_MEASURED = "Fork `0123456789ab`, 2026-12-23, median of 3 runs."
_OLD_IMG_SECTION = """### stable-diffusion-cpp

old measured line

| Model | File | Workload | Time |
| --- | --- | --- | ---: |
| img | `img-Q8_0.gguf` | 512x512 image, 8 steps | 9.9 s |"""


class ReadmeTests(unittest.TestCase):
    MANIFEST = {
        "tools": {
            "llama-cpp": {
                "models": {
                    "full": [
                        {"name": "lm", "file": "dir/lm-Q4_K_M.gguf"},
                        {"name": "speak", "file": "tts.gguf", "mode": "tts"},
                        {"name": "broken", "file": "x.gguf"},
                    ]
                }
            },
            "stable-diffusion-cpp": {
                "models": {
                    "full": [
                        {
                            "name": "img",
                            "file_tpl": "img-{quant}.gguf",
                            "width": 512,
                            "height": 512,
                            "steps": 8,
                        },
                        {
                            "name": "vid",
                            "file_tpl": "v.gguf",
                            "width": 704,
                            "height": 416,
                            "steps": 20,
                            "args": "-M vid_gen",
                        },
                    ]
                }
            },
        }
    }

    def test_sections_follow_manifest_order(self) -> None:
        arts = [
            _artifact(
                "llama-cpp",
                [("lm", "pp512 t/s", 1100.4), ("lm", "tg128 t/s", 92.25), ("speak", "s/run", 3.21)],
            ),
            _artifact(
                "stable-diffusion-cpp", [("img", "s/image", 12.34), ("vid", "s/image", 300.0)]
            ),
        ]
        block = benchmark.readme_table(
            list(reversed(arts)), self.MANIFEST, "host line", _FORK, "2026-12-23"
        )
        expected = f"""{benchmark.README_START}

host line

### llama-cpp

{_MEASURED}

| Model | File | pp512 t/s | tg128 t/s | Chat t/s | Chat + MTP t/s |
| --- | --- | ---: | ---: | ---: | ---: |
| lm | `lm-Q4_K_M.gguf` | 1100 | 92.2 | — | — |
| broken | `x.gguf` | failed | failed | — | — |

| Model | File | Workload | Time |
| --- | --- | --- | ---: |
| speak | `tts.gguf` | speak one sentence | 3.2 s |

### stable-diffusion-cpp

{_MEASURED}

| Model | File | Workload | Time |
| --- | --- | --- | ---: |
| img | `img-Q8_0.gguf` | 512x512 image, 8 steps | 12.3 s |
| vid | `v.gguf` | 704x416 video, 20 steps | 300.0 s |

{benchmark.README_END}"""
        self.assertEqual(block, expected)

    def test_mtp_entry_reports_chat_speed_with_and_without_drafting(self) -> None:
        entry = {"name": "q", "file": "q.gguf", "mode": "mtp", "n_predict": 256}
        med = {
            ("q", "pp512 t/s"): (1065.0, "t/s"),
            ("q", "tg128 t/s"): (90.4, "t/s"),
            ("q", "chat t/s"): (68.2, "t/s"),
        }
        self.assertEqual(
            benchmark._cells(entry, "llama-cpp", med), ["1065", "90.4", "68", "failed"]
        )
        manifest = {"tools": {"llama-cpp": {"models": {"full": [entry]}}}}
        art = _artifact("llama-cpp", [("q", m, v[0]) for (_, m), v in med.items()])
        block = benchmark.readme_table([art], manifest, "", _FORK, "2026-12-23")
        self.assertIn(
            "Chat: a 256-token answer through `llama-server`, without and with MTP drafting.", block
        )

    def test_song_steps_come_from_the_entry_args(self) -> None:
        med = {("a", "s/run"): (10.2, "s"), ("b", "s/run"): (20.3, "s")}
        a = {"name": "a", "task": "gen", "args": "--duration-seconds 30 --num-inference-steps 8"}
        b = {"name": "b", "task": "gen", "args": "--duration-seconds 30"}
        self.assertEqual(benchmark._cells(a, "audio-cpp", med), ["30 s song, 8 steps", "10.20 s"])
        self.assertEqual(benchmark._cells(b, "audio-cpp", med), ["30 s song", "20.30 s"])

    def test_single_run_after_warmup_is_labelled(self) -> None:
        art = _artifact("stable-diffusion-cpp", [("img", "s/image", 1.0)], runs=1, warmups=1)
        block = benchmark.readme_table([art], self.MANIFEST, "", _FORK, "2026-12-23")
        self.assertIn("\nFork `0123456789ab`, 2026-12-23, 1 run after 1 warm-up.\n", block)

    def test_sections_of_tools_not_rerun_are_kept(self) -> None:
        old_block = f"host\n\n### llama-cpp\n\nold lm\n\n{_OLD_IMG_SECTION}\n\n"
        kept = benchmark.kept_sections(old_block)
        self.assertEqual(kept["stable-diffusion-cpp"], _OLD_IMG_SECTION.split("\n"))
        art = _artifact("llama-cpp", [("lm", "pp512 t/s", 10.0), ("lm", "tg128 t/s", 2.0)])
        block = benchmark.readme_table([art], self.MANIFEST, "", _FORK, "2026-12-23", kept)
        self.assertIn("| lm | `lm-Q4_K_M.gguf` | 10 | 2.0 | — | — |", block)
        self.assertNotIn("old lm", block)
        self.assertTrue(block.endswith(f"{_OLD_IMG_SECTION}\n\n{benchmark.README_END}"))

    def test_an_older_layout_keeps_nothing(self) -> None:
        old = "| Tool | Model | File | Workload | Result | Measured |\n| a | b | c | d | e | f |"
        self.assertEqual(benchmark.kept_sections(old), {})

    def test_update_replaces_only_the_marked_block(self) -> None:
        text = f"intro\n{benchmark.README_START}\nold\n{benchmark.README_END}\noutro\n"
        new = benchmark.readme_update(
            text, f"{benchmark.README_START}\nnew\n{benchmark.README_END}"
        )
        self.assertEqual(
            new, f"intro\n{benchmark.README_START}\nnew\n{benchmark.README_END}\noutro\n"
        )

    def test_update_needs_both_markers(self) -> None:
        with self.assertRaises(ValueError):
            benchmark.readme_update("no markers", "x")

    def test_cli_writes_readme(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "m.json").write_text(json.dumps(self.MANIFEST))
            (d / "a.json").write_text(
                json.dumps(
                    _artifact("llama-cpp", [("lm", "pp512 t/s", 10.0), ("lm", "tg128 t/s", 2.0)])
                )
            )
            img = _OLD_IMG_SECTION
            (d / "R.md").write_text(f"x\n{benchmark.README_START}\n{img}\n{benchmark.README_END}\n")
            with contextlib.redirect_stdout(io.StringIO()):
                benchmark.main(
                    [
                        "readme",
                        "--manifest",
                        str(d / "m.json"),
                        "--readme",
                        str(d / "R.md"),
                        "--fork",
                        _FORK,
                        "--date",
                        "2026-12-23",
                        str(d / "a.json"),
                    ]
                )
            text = (d / "R.md").read_text()
            self.assertIn("| lm | `lm-Q4_K_M.gguf` | 10 | 2.0 | — | — |", text)
            self.assertIn(img, text)


if __name__ == "__main__":
    unittest.main()
