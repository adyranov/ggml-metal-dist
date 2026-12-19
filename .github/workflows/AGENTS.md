# AGENTS.md — .github/workflows/

GitHub Actions workflows for lint, validate, build, and release.

## Naming convention

- **`_` prefix** (e.g. `_validate.yml`): Reusable building blocks (`workflow_call` only).
- **No prefix** (e.g. `ci.yml`, `release.yml`): Trigger workflows that run on events (push, PR, dispatch).

## Security

- Pin actions to full SHA with a `# vX.Y.Z` comment.
- Top-level `permissions: contents: read` (elevate per-job only when needed).
- Pass `${{ }}` expressions via `env:`, never inline in `run:`.
- `persist-credentials: false` on checkout where applicable.

## Manifest-driven matrices

- Do not hand-edit tool/arch matrices.
- Generate through `scripts/dist.sh` plan commands after `jdx/mise-action`; `dist.sh` owns matrix and scope decisions.

## Caching

- The repository has 10 GB of cache with LRU eviction, and a pull request's caches are visible only to that pull request; `main`'s are visible to all. Key each cache on what its contents depend on, never on the whole `manifest.json`, or every manifest edit stores another copy.
- ccache: `ccache-${tool}-${os}-${arch}-${sha}`, restored by prefix. CI runs on `main` keep it warm for every pull request; release builds compile the same commands (`--work-dir` under the workspace) and share it. Before saving, evict entries the run did not use.
- `compile` type: ccache only (no model downloads). `run`/`integration`/`performance`: ccache and HF models.
- HF models: `_prefetch.yml` (Ubuntu) downloads once per tool; macOS `_validate.yml` jobs restore `hf-models-${tier}-${tool}-${models_hash}`, where the plan's matrix carries `models_hash`, a digest of the tool's `models` entries. Use `enableCrossOsArchive: true` on prefetch save and validate restore. `actions/cache/*` uses the runner-injected `ACTIONS_RUNTIME_TOKEN`, not `GITHUB_TOKEN` `actions` scope — keep reusable workflows at `contents: read` only.
- `cache-cleanup.yml` deletes a pull request's caches when it closes.

## Validation scope

- **`_prefetch.yml`**: Ubuntu job that runs `dist.sh prefetch` per tool (arch-independent matrix) and saves the HF cache.
- **`_validate.yml`**: Thin reusable workflow parameterized by a precomputed manifest matrix, `type`, and `tier`. Restores HF cache populated by `_prefetch.yml`, verifies files are present (`verify-hf-cache`), then builds/validates.
- **`ci.yml`**: PR, `main` and manual gate. Plans scope, prefetches models, reconciles ggml, and calls `_validate.yml`. Pull requests that change only `manifest.json` validate the affected tools; those that change only `.github/` or `.mise.toml` validate `ci.canary_tools`; anything else validates every tool. On pull requests x86_64 only compiles (`compile`); `main` and releases run its full validation.
- **`release.yml`**: Manual release. Plans the release, prefetches models, reconciles ggml, validates, builds matrix artifacts, and publishes.

## Homebrew speedups (macOS jobs)

- Set `HOMEBREW_NO_AUTO_UPDATE: "1"` and `HOMEBREW_NO_INSTALL_CLEANUP: "1"`.
- Suggest/install `ccache`; set `CCACHE_DIR`, `CCACHE_BASEDIR`, and CMake compiler launchers.

## Related external skill

For deeper CI prompt-injection and agentic-actions auditing, see [trailofbits/skills `agentic-actions-auditor`](https://github.com/trailofbits/skills/tree/main/plugins/agentic-actions-auditor) and [`differential-review`](https://github.com/trailofbits/skills/tree/main/plugins/differential-review) (CC-BY-SA-4.0). Links only — fetch on demand.
