# Complexity audit: is a feature worth its code?

Use this procedure for two things: auditing the repository for over-engineered features, and
checking a new PR before it adds one. The question each time: **is the code proportional to the
problem it solves, and is there a drastically simpler way that has been checked against the
source?**

The calibration case is issue #299. PR #318 pre-configured `ocr` from dsh's provider settings
with a 778-line seed script, seven `DSH_OCR_*` variables and 13 files. PR #329 did the same with
no image code at all: `OCR_HOME`, ocr's own `api_key_cmd`, a Compose `configs:` entry and a docs
section. A correct audit flags #318 and finds #329.

Claude Code users can run the generic version as the `complexity-audit` skill. This page adds what
is specific to this repository.

## Gate for new work

A PR that adds a new script, more than ~150 lines of image or runtime code, or new environment
variables states in its description why each of these would not do:

- a native mechanism: upstream, dsh, or the tool itself (config-dir variables, `*_FILE`/`*_cmd`
  options, dsh's `$DSH_HOME/.env`);
- the deployment's own Compose file (`configs`, `secrets`, environment, volumes);
- a docs section, for a one-off setup.

## Audit

1. **Feature units.** These are:
   - the seven additions listed in `AGENTS.md`;
   - the Superagent variant;
   - CI and release (`ci.yml`, `release-plan.sh`, `next-tag.sh`, `tag-scheme.sh`, Renovate);
   - each optional overlay (Pocket ID, tsdproxy, dind-sysbox, egress);
   - the checks themselves.

   Upstream's code is out of scope, but our patches to it are not.
2. **Cost.** Attribute every line to a feature, its share of the shared files included:
   - `scripts/smoke.sh` and `scripts/static-check.sh` sections;
   - the Dockerfile;
   - `.dockerignore`;
   - `scripts/write-manifest.sh`;
   - the docs, README, `AGENTS.md` and `agents/AGENTS.md`.

   Count environment variables and compose keys, and `fix` commits on the feature's paths. Use
   `git log --first-parent --format='@@%h %s' --numstat` for history.
3. **Value.**
   - Read the issue and PR that introduced the feature.
   - Ask who needs it: every image user, or one optional deployment.
   - Deletion test: without the feature, does a user problem come back, or does the complexity
     just vanish?
4. **Simpler alternative.** Check, in order:
   - Does upstream or dsh already do it? Look in the base image, under
     `/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/*/lib`.
   - Does the tool do it?
   - Can Compose do it declaratively?
   - Would docs do?

   Red flags:
   - wiring files outnumber logic files;
   - a script for a convenience;
   - parsing another program's config;
   - one variable per field;
   - two input forms for one setting;
   - the same cases tested in both `static-check.sh` and `smoke.sh`.
5. **Verify, then doubt.**
   - Prove the alternative in the built image or in the source, and cite the evidence.
   - Then steelman the existing code: list what the simpler version loses (a fail-closed check,
     a precedence rule, a user's existing setup).
6. **Verdict:**
   - **keep**, with a one-line reason;
   - **trim**;
   - **replace**;
   - **remove**.

   Give the saving, what is lost and what deployments must change, and a strength: Strong, Worth
   exploring or Speculative.

## Recorded decisions

The invariants in `AGENTS.md` are maintainer decisions. A finding that contradicts one (for
example the `BASH_ENV` exception, the fence patch's test, checksum verification, or the
Superagent's fail-closed seeding) says so in its first line. It is raised only when the saving is
large and the alternative is verified.

The maintainer has also settled what is **not** over-engineering here. The first audit's rejected
findings record why:

- **Smoke tests of plugins and upstream code running on the image are warranted (#335).** dsh's
  APIs still break often between releases. A plugin's own CI tests against the dsh version in
  its dev dependencies, and only when the plugin's repository changes. Only the image's smoke test
  runs the exact combination we ship after an upstream bump.
- **A simplification that weakens a security property is a no-go (#334).** This covers a
  precedence rule that lets a workspace file shadow the deployment's key, and losing a fail-closed
  start. The saving does not matter.
- **Declarative setup that spares users a UI is worth its code (#337).** For example, Pocket ID's
  bootstrap through its API (~250 lines). Docs-only setup is right for optional tools, as in
  #329; it is not a substitute for a declarative deployment the maintainer chose.

## Output

- One issue per trim, replace or remove finding.
- Search open and closed issues first.
- Title: `simplify: <feature>: <change>`.
- Labels: `enhancement` and `no-agent`.
- The body carries:
  - the problem the feature solves;
  - its cost;
  - the alternative and its evidence;
  - what is lost;
  - the migration for existing deployments.
- Acting on a finding is a maintainer's decision. A finding closed as not planned, with its reason,
  is the record that keeps the next audit from raising it again.
