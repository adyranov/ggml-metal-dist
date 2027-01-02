"""Tests for studio/ggml-metal-studio: the llama-swap config it writes from the manifest."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_ROOT = Path(__file__).resolve().parent.parent.parent
_loader = importlib.machinery.SourceFileLoader(
    "ggml_metal_studio", str(_ROOT / "studio" / "ggml-metal-studio")
)
_spec = importlib.util.spec_from_loader("ggml_metal_studio", _loader)
assert _spec is not None
studio = importlib.util.module_from_spec(_spec)
_loader.exec_module(studio)


class StudioConfigTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.manifest = json.loads((_ROOT / "manifest.json").read_text())
        bindir = self.tmp / "bin"
        bindir.mkdir()
        for name in ("llama-server", "sd-server", "audiocpp_server"):
            (bindir / name).write_text("#!/bin/sh\n")
            (bindir / name).chmod(0o755)
        env = {
            "PATH": str(bindir),
            "HF_HUB_CACHE": str(self.tmp / "hub"),
            "XDG_DATA_HOME": str(self.tmp / "data"),
        }
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _cache_all(self) -> None:
        for e in studio.entries(self.manifest):
            for repo, pattern in e["files"]:
                snap = self.tmp / "hub" / ("models--" + repo.replace("/", "--")) / "snapshots" / "x"
                path = snap / pattern.replace("*", "a")
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("")

    def test_empty_cache_offers_only_audio_ui(self) -> None:
        config, notes = studio.build_config(self.manifest, self.tmp / "audio")
        self.assertEqual(list(config["models"]), ["audiocpp_auto"])
        self.assertEqual(notes, [])

    def test_cached_prefers_the_revision_refs_main_names(self) -> None:
        root = self.tmp / "hub" / "models--o--r"
        for rev in ("aaa", "bbb"):
            (root / "snapshots" / rev).mkdir(parents=True)
            (root / "snapshots" / rev / "m.gguf").write_text(rev)
        (root / "refs").mkdir()
        (root / "refs" / "main").write_text("bbb")
        hit = studio.cached("o/r", "m.gguf")
        self.assertEqual(hit and hit.parent.name, "bbb")

    def test_pull_of_cached_models_needs_no_download_tool(self) -> None:
        # PATH holds only the fake servers, so a download would exit for want of hf or uv
        self._cache_all()
        cfg = self.tmp / "config.yaml"
        self.assertEqual(studio.main(["--config", str(cfg), "pull", "kokoro-82m"]), 0)
        self.assertIn("kokoro-82m", json.loads(cfg.read_text())["models"])
        self.assertFalse((self.tmp / "config.yaml.tmp").exists())

    def test_every_cached_model_is_served(self) -> None:
        self._cache_all()
        config, _ = studio.build_config(self.manifest, self.tmp / "audio")
        models = config["models"]
        ids = {e["id"] for e in studio.entries(self.manifest)}
        self.assertEqual(set(models), ids | {"audiocpp_auto"})
        for model in models.values():
            self.assertRegex(model["cmd"], r"--(listen-)?port \$\{PORT\} ")
        # TTS through llama-tts, embeddings and edits with a source-tree image are left out
        self.assertNotIn("Phonon-31M-TTS", models)
        self.assertNotIn("Qwen3-Embedding-0.6B", models)
        self.assertNotIn("flux3-image-klein-edit", models)
        # smoke-test toys marked "studio": false
        self.assertNotIn("Qwen3-0.6B", models)
        self.assertNotIn("sdxs-512", models)
        self.assertIn("--task gen", models["ace-music-v1-flash"]["cmd"])
        self.assertEqual(models["ming-3.0-tts-0.5b"]["capabilities"]["out"], ["audio"])
        video = models["fastwan2.2-ti2v-5b"]
        self.assertEqual(video["capabilities"]["out"], ["video"])
        self.assertNotIn("-M", video["cmd"].split())
        self.assertIn("--task asr", models["parakeet-tdt-0.6b-v3"]["cmd"])
        mtp = models["Qwen4-35B-A3B"]["cmd"]
        self.assertIn("--spec-type draft-mtp", mtp)
        first = Path(mtp.split(" -m ")[1].split()[0])
        self.assertTrue(first.is_symlink())
        self.assertTrue((first.parent / first.name.replace("00001-of", "00002-of")).is_symlink())


if __name__ == "__main__":
    unittest.main()
