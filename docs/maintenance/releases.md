# Updates and releases

How a change reaches a published image. The user-facing summary is the
README's "How it stays up to date".

```text
Renovate (self-hosted in Actions, cron every 2h; GitHub skips many runs: ~1-2 a day in practice)
  └─ PR per update: upstream images (3 pins, one PR) · yq/fzf/atuin (+ sha256 refresh)
                    · ocr (weekly, + sha256 refresh) · dsh plugins · dsh-superagent fork commit (+ sha256 refresh)
                    · npm CLIs · Python libs · Actions                    + "Dependency Dashboard" issue
       └─ CI: static checks → build 4 variants × amd64+arm64 → smoke test each → `images`
            ├─ green → merged by Renovate (triggered by CI workflow_run) → main CI (build + smoke)
            │            └─ if the PR changed an upstream image pin → publish the 4 variant tags + moving tags
            │               and create the GitHub Release (generated notes)
            └─ red   → stays open until a maintainer pushes a fix to the PR (fix-ci-failure.md)
```

The weekly rebuild (Monday 04:00 UTC) picks up Debian security updates and any
tool or plugin bump merged meanwhile. It publishes (and creates a release) only
if some variant's image inventory (`/opt/devtools/MANIFEST.txt`) changed.

GitHub's native auto-merge does not honor ruleset `bypass_actors`, so
`renovate.json5` disables it (`platformAutomerge: false`) and
`.github/workflows/renovate.yml` triggers on a green `CI` `workflow_run` for
`renovate/*` PRs. Renovate then merges the green PR directly as the app, which
the review ruleset exempts from review, without waiting for the next scheduled
run. It also runs when a person ticks a Renovate checkbox (the rebase/retry box
of a `renovate/*` PR, or a box of the Dependency Dashboard issue), through
`pull_request_target` and `issues` `edited` events, so the request is handled
at once rather than at the next scheduled run, which GitHub often delays by
hours.

Every other PR needs an approving review (or a deliberate admin bypass, a
maintainer's call) before it merges.

## Releasing by hand

Other merged bumps do not publish by themselves. To ship them sooner, a
maintainer cuts a release:

```bash
gh release create "$(scripts/next-tag.sh)" --generate-notes
```

CI then builds that commit and publishes the four variant tags for that N (plus
the moving tags). The tag must be the next free `<X-rN>-augmented.<N>` and the
commit must be on `main`; otherwise the run fails before pushing anything (and
the release you created stays, without images: delete it and retry). A release
on an older commit of `main` is published under its own tags but does not move
the moving tags. Push, weekly and manual runs only ever publish the tip of
`main`, so re-running an old run cannot republish old code.

## Staggered upstream variants

Upstream sometimes publishes the variants of a release at different times. The
grouped upstream PR stays red, because static-check requires all three pins to
name the same release, until every variant exists.

## Why Renovate and not Dependabot

Dependabot opens PRs only, never issues. It can't follow `FROM ${ARG}`
([dependabot-core#4597](https://github.com/dependabot/dependabot-core/issues/4597)),
binaries downloaded from GitHub Releases, or packages installed inline by a
Dockerfile. It also treats `-rc`/`-alpha` tags as prereleases. Renovate
handles all of these with one config, and its Dependency Dashboard issue gives
the issue-based overview.
