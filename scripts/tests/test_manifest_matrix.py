"""Tests for manifest_cli.py matrix scoping and the model-cache key."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

_ROOT = Path(__file__).resolve().parent.parent.parent
_CLI = _ROOT / "scripts" / "manifest_cli.py"


class ManifestMatrixTests(unittest.TestCase):
    def setUp(self) -> None:
        self.data = json.loads((_ROOT / "manifest.json").read_text())
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.manifest = Path(tmp.name) / "manifest.json"

    def _cli(self, *args: str) -> subprocess.CompletedProcess:
        self.manifest.write_text(json.dumps(self.data))
        return subprocess.run(
            [sys.executable, str(_CLI), *args],
            capture_output=True,
            text=True,
            env={**os.environ, "MANIFEST": str(self.manifest)},
        )

    def _matrix(self, *args: str) -> list[dict]:
        proc = self._cli("matrix", *args)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)["include"]

    def _hashes(self) -> dict[str, str]:
        return {row["tool"]: row["models_hash"] for row in self._matrix("prefetch")}

    def test_models_hash_ignores_build_flags_and_tracks_models(self) -> None:
        before = self._hashes()
        self.data["tools"]["llama-cpp"]["cmake_flags"].append("-DEXAMPLE=ON")
        self.assertEqual(self._hashes(), before)
        self.data["tools"]["llama-cpp"]["models"]["smoke"][0]["name"] += "-changed"
        after = self._hashes()
        self.assertNotEqual(after["llama-cpp"], before["llama-cpp"])
        self.assertEqual(after["whisper-cpp"], before["whisper-cpp"])

    def test_build_rows_carry_the_prefetch_models_hash(self) -> None:
        hashes = self._hashes()
        for row in self._matrix("run"):
            if row["tool"] in hashes:
                self.assertEqual(row["models_hash"], hashes[row["tool"]])

    def test_tools_and_compile_arch_scope_the_build_matrix(self) -> None:
        rows = self._matrix("run", "--tools", "ggml,llama-cpp", "--compile-arch", "x86_64")
        self.assertEqual({row["tool"] for row in rows}, {"ggml", "llama-cpp"})
        self.assertEqual({row["type"] for row in rows if row["arch"] == "x86_64"}, {"compile"})
        self.assertEqual({row["type"] for row in rows if row["arch"] == "arm64"}, {"run"})

    def test_unknown_canary_tool_is_rejected(self) -> None:
        self.data["ci"]["canary_tools"] = ["no-such-tool"]
        proc = self._cli("tools")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("no-such-tool", proc.stderr)


if __name__ == "__main__":
    unittest.main()
