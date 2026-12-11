# Add a tool, library or plugin to the image

Each kind of addition touches several files that must stay consistent; CI
catches most omissions, this list catches them before you push. Check first
that the addition is in scope (the image adds developer tooling, no AI
coding-agent CLIs and nothing upstream already ships: see "Developer tools"
in `README.md` and the invariants in `AGENTS.md`).

| Adding… | Files to change |
| --- | --- |
| **Debian package** | the apt list in `Dockerfile` (unpinned: it follows the base and the weekly rebuild). |
| **Release binary** | `ARG <TOOL>_VERSION` with a `# renovate:` comment and two `<TOOL>_SHA256_*` ARGs in `Dockerfile`, the download in its `RUN` step, an entry in `TOOLS` in `scripts/refresh-checksums.py`; then fill the hashes with `python3 scripts/refresh-checksums.py --tool <depName>` (never by hand). |
| **npm CLI** | `tools/npm/package.json` (exact version), the regenerated lockfile (`cd tools/npm && npm install --package-lock-only --ignore-scripts`), an `allowScripts` decision for every new package with install scripts (`npm install-scripts ls`), and the bin list of the Dockerfile's `npm ci` step. |
| **Python library** | an exact `==` pin in `tools/python/requirements.txt` (it needs cp313 wheels for x86_64 and aarch64; `static-check.sh --online` resolves both), and the Python section of `agents/AGENTS.md`. If its import name differs from the package name, the import check in `scripts/smoke.sh` too. |
| **dsh plugin** | an exact pin in `tools/dsh-plugins/package.json` (a `github:<owner>/<repo>#<commit>` pin if it is not on npm), plus `dshPlugins.enabled` only if it should start enabled (a maintainer decision; it must then be compatible with the base dsh), a line in `agents/AGENTS.md`, a row in the README plugin table and a section in `docs/plugins.md`. |

In every case:

- A new command goes in the `<!-- commands -->` table of `agents/AGENTS.md`
  (the model-facing file). The smoke test checks that every command listed
  there exists, so that is also what tests it.
- `README.md` ("Developer tools"), `AGENTS.md` and `agents/AGENTS.md` describe
  the image as it is after your change.
- Run `scripts/static-check.sh --online`, then build and smoke-test (or let
  the PR's CI do it).
