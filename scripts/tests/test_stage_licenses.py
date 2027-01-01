"""Tests for lib.sh stage_licenses (the license files copied into a release archive)."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

_LIB = Path(__file__).resolve().parent.parent / "lib.sh"


class StageLicensesTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.src = Path(tmp.name) / "src"
        self.stage = Path(tmp.name) / "stage"
        self.stage.mkdir()

    def _file(self, rel: str, text: str | None = None) -> None:
        path = self.src / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text if text is not None else rel + "\n")

    def _stage(self):
        return subprocess.run(
            [
                "/bin/bash",
                "-c",
                f'. "{_LIB}"; stage_licenses "$1" "$2"',
                "_",
                str(self.src),
                str(self.stage),
            ],
            capture_output=True,
            text=True,
            timeout=20,
            check=False,
        )

    def test_names_each_component(self) -> None:
        self._file("LICENSE", "tool\n")
        self._file("ggml/LICENSE")
        self._file("licenses/LICENSE-jsonhpp")
        self._file("thirdparty/LICENSE.darts_clone.txt")
        self._file("thirdparty/opus/COPYING")
        self._file("thirdparty/opus/LICENSE_PLEASE_READ.txt")
        self._file("external/libyaml/License")

        proc = self._stage()

        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(
            sorted(p.name for p in self.stage.iterdir()),
            [
                "LICENSE",
                "LICENSE-darts_clone",
                "LICENSE-ggml",
                "LICENSE-jsonhpp",
                "LICENSE-libyaml",
                "LICENSE-opus",
                "LICENSE-opus-2",
            ],
        )
        self.assertEqual((self.stage / "LICENSE").read_text(), "tool\n")
        self.assertEqual((self.stage / "LICENSE-ggml").read_text(), "ggml/LICENSE\n")

    def test_skips_build_tests_and_non_licenses(self) -> None:
        self._file("LICENSE")
        self._file("build/dep/LICENSE")
        self._file("tests/model/LICENSE")
        self._file("docs/x/COPYING")
        self._file("cmake/license.cmake")
        self._file("a/b/c/LICENSE")  # deeper than a vendored source's root

        proc = self._stage()

        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual([p.name for p in self.stage.iterdir()], ["LICENSE"])

    def test_missing_top_level_license_fails(self) -> None:
        self._file("ggml/LICENSE")

        proc = self._stage()

        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("no license file", proc.stderr)


if __name__ == "__main__":
    unittest.main()
