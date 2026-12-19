"""Tests for the lib.sh GPU lock (mkdir lock, re-entrancy, stale takeover, exit release)."""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

_LIB = Path(__file__).resolve().parent.parent / "lib.sh"


class GpuLockTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.lock = Path(tmp.name) / ".gpu.lock"
        self.env = {
            **{k: v for k, v in os.environ.items() if k != "DIST_GPU_LOCK_HELD"},
            "GPU_LOCK_DIR": str(self.lock),
        }

    def _sh(self, script: str, timeout: float = 20, env: dict | None = None):
        return subprocess.run(
            ["/bin/bash", "-c", f". '{_LIB}'; {script}"],
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env or self.env,
            check=False,
        )

    def test_acquire_records_pid_and_releases_on_exit(self) -> None:
        proc = self._sh('gpu_lock_acquire; cat "$GPU_LOCK_DIR/pid"; echo "$DIST_GPU_LOCK_HELD"')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        pid, held = proc.stdout.split()
        self.assertTrue(pid.isdigit())
        self.assertEqual(held, "1")
        self.assertFalse(self.lock.exists(), "trap must release the lock at exit")

    def test_release_is_noop_when_not_owner(self) -> None:
        self.lock.mkdir()
        (self.lock / "pid").write_text("1\n")
        proc = self._sh("gpu_lock_release")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(self.lock.exists())

    def test_child_with_held_flag_skips_acquire(self) -> None:
        child = f"bash -c \". '{_LIB}'; gpu_lock_acquire; echo child-ok\""
        proc = self._sh(f'gpu_lock_acquire; {child}; cat "$GPU_LOCK_DIR/pid"; echo $$')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        child, pid, parent = proc.stdout.split()
        self.assertEqual(child, "child-ok")
        self.assertEqual(pid, parent, "child must not take over or rewrite the parent's lock")

    def test_stale_lock_is_taken_over(self) -> None:
        dead = subprocess.Popen(["/usr/bin/true"])
        dead.wait()
        self.lock.mkdir()
        (self.lock / "pid").write_text(f"{dead.pid}\n")
        proc = self._sh('gpu_lock_acquire; cat "$GPU_LOCK_DIR/pid"; echo $$')
        self.assertEqual(proc.returncode, 0, proc.stderr)
        pid, me = proc.stdout.split()
        self.assertEqual(pid, me)
        self.assertIn("stale", proc.stderr)

    def test_live_holder_blocks(self) -> None:
        holder = subprocess.Popen(["/bin/sleep", "30"])
        self.addCleanup(holder.wait)
        self.addCleanup(holder.kill)
        self.lock.mkdir()
        (self.lock / "pid").write_text(f"{holder.pid}\n")
        with self.assertRaises(subprocess.TimeoutExpired):
            self._sh("gpu_lock_acquire; echo acquired", timeout=3)
        self.assertEqual((self.lock / "pid").read_text().strip(), str(holder.pid))


if __name__ == "__main__":
    unittest.main()
