# Fix a red CI run

Applies to any failed `ci.yml` run: a Renovate PR that does not auto-merge, a
PR of your own, or a red push/weekly run on `main`. The fix lands as a commit
on the PR's branch, or on a new branch with its own PR for `main` (never a
direct push).

1. **Classify the failure.** Open the failed job and search its log for the
   first `FAIL`, `error`, `PATCH GUARD`, `PLUGIN GUARD`, `sha256sum: WARNING`
   or `npm error` (`gh run view <run-id> --log-failed`).

   | Job / symptom | Likely cause | Go to |
   | --- | --- | --- |
   | `validate`, `static-check` line `FAIL ...` | pin/lockfile/checksum inconsistency | fix the named check, rerun `scripts/static-check.sh --online` |
   | `build`, `PATCH GUARD:` / `PLUGIN GUARD:` / `test-dsh-fence:` / `test-dsh-tool-jobs:` | upstream changed something a patch or guard relies on | [bump-upstream.md](bump-upstream.md) |
   | `build`, `sha256sum: WARNING` / `FAILED` | checksum ARG stale or asset renamed | [bump-tool.md](bump-tool.md#checksums-release-binaries-yq-fzf-atuin-ocr) |
   | `build`, `npm error` / `ERESOLVE` / `EBADENGINE` / allowScripts | npm bump problem | [bump-tool.md](bump-tool.md#npm-toolsnpm) |
   | `build`, `pip` `No matching distribution` / `ResolutionImpossible` | Python bump problem | [bump-tool.md](bump-tool.md#python-toolspythonrequirementstxt) |
   | `build`, `apt-get` `Unable to locate package` | Debian package renamed or removed | [bump-tool.md](bump-tool.md#debian-packages) |
   | `smoke.sh` `FAIL ...` | runtime regression | read that check in `scripts/smoke.sh` and fix the cause, not the check |
   | `validate`, `smoke-tsdproxy.sh` `FAIL shipped config: ...` | a tsdproxy bump exposes its dashboard to other containers again | keep the PR unmerged; find another loopback-only setting in that release's config code (`applyDockerDefaults`), or hold tsdproxy back and report upstream. Never relax the test. |
   | `validate`, `smoke-dind-kata.sh` `FAIL ...`, `/dev/kvm is missing` or a Kata download / checksum failure | a `docker:dind` bump or a change to `dind/` or the Kata overlay broke the sidecar; or the runner lost KVM; or `KATA_VER` / its sha256 drifted from `docs/kata-docker.md` | read that check in `scripts/smoke-dind-kata.sh` and fix the cause, not the check (a `dind-guard` FAIL means a firewall regression: keep the bump unmerged); for a missing `/dev/kvm`, re-run on another runner image or hold the change, and say so; bump `KATA_VER`, its sha256 in `ci.yml` and the guide together |
   | transient (`502`, `rate limit`, `ECONNRESET`, runner lost) | infrastructure | re-run the failed jobs (`gh run rerun <run-id> --failed`) |

2. **Reproduce what you can locally.** `scripts/static-check.sh --online`
   covers everything but the image build and the smoke test; those need
   Docker (see the dev loop in `AGENTS.md`), or CI on the PR.
3. **Fix minimally.** Prefer holding back a single dependency at its last
   working version over rewriting install logic, and say so in the commit
   message so the hold-back is revisited later.
4. **Push and watch** (`gh pr checks <pr> --watch`). The PR still needs an
   approving review (or a maintainer's bypass) before it merges; Renovate
   PRs auto-merge again once green.

If the failure is outside this repository (for example upstream published a
broken image), do not work around it here: open an issue that links the run
and, where it belongs, report it upstream.

Some fixes look tempting and are never the fix: deleting or loosening a patch
guard, weakening `smoke.sh`, `test-dsh-fence.mjs` or `test-dsh-tool-jobs.mjs`, disabling a check,
hand-editing a checksum, or force-pushing. `AGENTS.md` lists the invariants
behind each.
